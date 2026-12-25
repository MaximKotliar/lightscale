import CryptoKit
import Foundation
import MachO.dyld.utils

/// The built hook files the app installs (bundled in the app's Resources/Hook).
/// Arm Neural Super Sampling: kernels and Arm's weights (nss_high.bin, nss_midlow.bin, from nss-metal, with Arm's
/// license and acceptable-use terms next to them), all shipped with the hook, in one folder the hook reads.
enum NSSFiles {
    static var directory: URL { HookFiles.root.appending(path: "nss") }
    /// Arm's license for the weights and its acceptable-use terms, as shipped with the app (or installed).
    static func terms(_ file: String) -> URL? {
        let candidates = [HookFiles.source?.appending(path: "NSSWeights/\(file)"), directory.appending(path: file)]
        return candidates.compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0.path) }
    }
    static let licenseFile = "Arm_AI_Model_Community_License_v1_0_PRE-1154.pdf"
    static let acceptableUseFile = "ACCEPTABLE_USE.md"
    static var isReady: Bool {
        ["nss.metallib", "nss_high.bin", "nss_midlow.bin"].allSatisfy {
            FileManager.default.fileExists(atPath: directory.appending(path: $0).path)
        }
    }
}

enum HookFiles {
    static let required = ["lsfghook.dll", "lsfghook.so", "lsfghook.placeholder.dll", "liblsfgbridge.dylib",
                           "dinput8.dll", "version.dll", "winmm.dll"]

    /// Where the built hook files are: the app bundle, LSFG_HOOK_DIR, or hook/build in a checkout.
    static var source: URL? {
        var candidates: [URL] = []
        if let resources = Bundle.main.resourceURL { candidates.append(resources.appending(path: "Hook")) }
        if let dir = ProcessInfo.processInfo.environment["LSFG_HOOK_DIR"] { candidates.append(URL(fileURLWithPath: dir)) }
        var dir = Bundle.main.executableURL?.deletingLastPathComponent()
        for _ in 0..<8 {
            guard let d = dir else { break }
            candidates.append(d.appending(path: "hook/build"))
            dir = d.deletingLastPathComponent()
        }
        // Keep dangling native files visible so install can explain why the selected payload is invalid.
        return candidates.first { candidate in
            required.allSatisfy { fileExists(candidate.appending(path: $0), includingDanglingLinks: nativeFiles.contains($0)) }
        }
    }

    /// Shared install location, added to each hooked bottle's DLL search path.
    static var root: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/\(AppName.folder)")
    }
    /// Where the data lived before the rename (still in older bottles' LibPath).
    static var legacyRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/lsfg-metal")
    }

    /// Moves the data from the old folder to the new one, once, and leaves a link at the old path so bottles set up
    /// before the rename (their LibPath names it) and hooks that look there still find everything.
    static func migrateLegacyFolder() {
        let fm = FileManager.default
        let old = legacyRoot, new = root
        let oldIsLink = (try? fm.destinationOfSymbolicLink(atPath: old.path)) != nil
        guard !oldIsLink, fm.fileExists(atPath: old.path) else { return }
        guard !fm.fileExists(atPath: new.path) else { return }   // both exist: leave them alone
        do {
            try fm.moveItem(at: old, to: new)
            try fm.createSymbolicLink(at: old, withDestinationURL: new)
        } catch {
            NSLog("\(AppName.display): moving \(old.path) to \(new.path) failed: \(error)")
        }
    }
    static func builtinDir(in root: URL) -> URL { root.appending(path: "wine/x86_64-windows") }
    fileprivate static let nativeFiles = ["lsfghook.so", "liblsfgbridge.dylib"]
    static let scalingBridge = "liblssbridge.dylib"

    static func isSymbolicLink(_ file: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: file.path)) != nil
    }

    static func fileExists(_ file: URL, includingDanglingLinks: Bool) -> Bool {
        FileManager.default.fileExists(atPath: file.path) || (includingDanglingLinks && isSymbolicLink(file))
    }

    static func hasScalingBridge(in directory: URL) -> Bool {
        fileExists(directory.appending(path: scalingBridge), includingDanglingLinks: true)
    }

    static func requiresScalingBridge(from source: URL?) -> Bool {
        Bundle.main.bundleURL.pathExtension == "app" || source.map { hasScalingBridge(in: $0) } == true
    }

    static func requireUniversalPayload(in directory: URL, requiresScaling: Bool, rejectSymlinks: Bool = false) throws {
        for name in requiresScaling || hasScalingBridge(in: directory) ? nativeFiles + [scalingBridge] : nativeFiles {
            let file = directory.appending(path: name)
            if rejectSymlinks, isSymbolicLink(file) { throw InstallError.linkedHookSource(file) }
            guard isUniversalMachO(file) else { throw InstallError.incompatibleHookFile(file) }
        }
    }

    static func isUniversalMachO(_ file: URL) -> Bool {
        var architectures: Set<String> = []
        let result = macho_for_each_slice(file.path) { slice, _, _, _ in
            if let name = macho_arch_name_for_mach_header(slice) { architectures.insert(String(cString: name)) }
        }
        return result == 0 && architectures.isSuperset(of: ["arm64", "x86_64"])
    }

    /// The hook's version. Raise it when an update changes what games run: anything under hook/, the LSFG and
    /// Lossless Scaling bridges, the baked kernels, NSS's kernels or weights, the proxies. Games then show
    /// "older hook" with an Update button; app updates that leave it alone don't ask.
    static let version = 6
    /// What each install writes (`version`), so an app update can tell its games use an older hook.
    private static func versionFile(in root: URL) -> URL { root.appending(path: "hook.version") }
    /// Before the number, installs wrote a hash of the bundled files. These are the releases whose hook is version 1.
    static let version1Hashes: Set<String> = ["a9a643f20c70a33f", "d25f7885bdfa03f2", "5dc4f4d48af5a365"]   // 0.17, 0.18, 0.19
    static func installedVersion(in file: URL) -> Int? {
        guard let text = (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        else { return nil }
        return Int(text) ?? (version1Hashes.contains(text) ? 1 : nil)   // an older hash: older than any number
    }

    static func needsUpdate(in root: URL = HookFiles.root, requiresScaling: Bool = HookFiles.requiresScalingBridge(from: HookFiles.source),
                            installedBottles: Set<Bottle> = [], legacyRoot: URL = HookFiles.legacyRoot) -> Bool {
        let installed = installedVersion(in: versionFile(in: root)) ?? 0
        guard installed == version else { return installed < version }
        // A current marker doesn't guarantee either the payload or the path the bottle loads is current.
        return (try? requireUniversalPayload(in: builtinDir(in: root), requiresScaling: requiresScaling)) == nil
            || installedBottles.contains { HookInstaller.hasStaleLegacyLibPath(in: $0, root: root, legacyRoot: legacyRoot) }
    }

    static func requireNoNewerInstall(in root: URL) throws {
        guard (installedVersion(in: versionFile(in: root)) ?? 0) <= version else { throw InstallError.newerHookInstalled }
    }

    static func recordInstall(in root: URL, requiresScaling: Bool) throws {
        try requireNoNewerInstall(in: root)
        try requireUniversalPayload(in: builtinDir(in: root), requiresScaling: requiresScaling)
        try String(version).write(to: versionFile(in: root), atomically: true, encoding: .utf8)
    }

    /// Our proxies load "lsfghook.dll" (stored as UTF-16), which identifies them among other mods' DLLs.
    static func isOurProxy(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count < 1_000_000 else { return false }
        return data.range(of: Data("lsfghook.dll".utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })) != nil
    }
}

enum InstallError: LocalizedError {
    case hookFilesMissing, incompatibleHookFile(URL), linkedHookSource(URL), newerHookInstalled, crossOverMissing, blocked(String), otherLibPath

    var errorDescription: String? {
        switch self {
        case .hookFilesMissing: "The hook files are missing. Reinstall the app or rebuild it with scripts/build-app.sh."
        case let .incompatibleHookFile(file):
            "\(file.path) is missing or doesn't contain both arm64 and x86_64 Mach-O slices. Reinstall the app or rebuild it with scripts/build-app.sh, then retry the hook install."
        case let .linkedHookSource(file):
            "\(file.path) is a symbolic link. Select a hook build with regular native files, then retry the hook install."
        case .newerHookInstalled: "A newer hook is already installed. Use the newer Lightscale app to install or repair it."
        case .crossOverMissing: "CrossOver isn't installed."
        case let .blocked(reason): reason
        case .otherLibPath: "This bottle already sets a custom LibPath; add \(AppName.display)'s folder to it by hand."
        }
    }
}

/// Installs and removes the hook for one game. Same steps and markers as hook/install.sh:
/// 1. hook files in ~/Library/Application Support/Lightscale/wine/x86_64-windows
/// 2. a marked [Wine] LibPath block in the bottle's cxbottle.conf
/// 3. a placeholder lsfghook.dll in the bottle's system32
/// 4. the proxy DLL next to the game's exe
/// 5. a per-game DllOverride (<proxy> = native,builtin) in the bottle's registry
enum HookInstaller {
    static let libPathMarker = "lsfg-metal"   // marks our block in cxbottle.conf; kept so existing blocks still match

    static func install(_ game: Game, crossOver: CrossOverInstall?) async throws {
        let proxy: ProxyDLL
        switch game.status {
        case let .ready(p), let .installed(p): proxy = p   // installed: an update puts the current files in place
        case let .blocked(reason): throw InstallError.blocked(reason)
        }
        guard let source = HookFiles.source else { throw InstallError.hookFilesMissing }
        guard let crossOver else { throw InstallError.crossOverMissing }
        let fm = FileManager.default
        let root = HookFiles.root
        let requiresScaling = HookFiles.requiresScalingBridge(from: source)

        try installBuiltin(from: source, in: root, requiresScaling: requiresScaling)
        // NSS upscaler: kernels, and Arm's weights with their license files (Arm AI Model Community License).
        let nssLib = source.appending(path: "nss.metallib")
        if fm.fileExists(atPath: nssLib.path) {
            try fm.createDirectory(at: NSSFiles.directory, withIntermediateDirectories: true)
            try replace(NSSFiles.directory.appending(path: "nss.metallib"), with: nssLib)
        }
        let weights = source.appending(path: "NSSWeights")
        for file in (try? fm.contentsOfDirectory(atPath: weights.path)) ?? [] {
            try fm.createDirectory(at: NSSFiles.directory, withIntermediateDirectories: true)
            try replace(NSSFiles.directory.appending(path: file), with: weights.appending(path: file))
        }
        // Pre-baked kernels, when the app was built with them.
        let baked = source.appending(path: "baked")
        if fm.fileExists(atPath: baked.path) { try replace(HookFiles.builtinDir(in: root).appending(path: "baked"), with: baked) }
        try setUpBottle(game.bottle, source: source, root: root, legacyRoot: HookFiles.legacyRoot)
        // Lightscale's OptiScaler under the proxy's name (FSR picked before the hook went in) or under a name the
        // game doesn't load (0.14 and earlier) moves to the right one, which this runs for on every app update.
        let current = OptiScaler.installedName(in: game)
        let movesOptiScaler = current != nil && current != OptiScaler.freeName(in: game)
        if movesOptiScaler { try await OptiScaler.remove(game, crossOver: crossOver) }
        try replace(game.folder.appending(path: proxy.fileName), with: source.appending(path: proxy.fileName))
        try await crossOver.reg(["add", overrideKey(game), "/v", proxy.rawValue, "/d", "native,builtin", "/f"], in: game.bottle)
        if movesOptiScaler, OptiScaler.freeName(in: game) != nil { try await OptiScaler.install(game, crossOver: crossOver) }
        try HookFiles.recordInstall(in: root, requiresScaling: requiresScaling)
    }

    static func installBuiltin(from source: URL, in root: URL, requiresScaling: Bool) throws {
        try HookFiles.requireNoNewerInstall(in: root)
        try HookFiles.requireUniversalPayload(in: source, requiresScaling: requiresScaling, rejectSymlinks: true)
        let builtin = HookFiles.builtinDir(in: root)
        let scaling = builtin.appending(path: HookFiles.scalingBridge)
        let copiesScaling = HookFiles.hasScalingBridge(in: source)
        if !copiesScaling, HookFiles.fileExists(scaling, includingDanglingLinks: true), !HookFiles.isUniversalMachO(scaling) {
            throw InstallError.blocked("The installed \(HookFiles.scalingBridge) is incompatible, and the selected hook has no replacement. Rebuild a complete hook payload with hook/build.sh, including the universal scaling bridge, then retry.")
        }

        try FileManager.default.createDirectory(at: builtin, withIntermediateDirectories: true)
        for file in ["lsfghook.dll"] + HookFiles.nativeFiles + (copiesScaling ? [HookFiles.scalingBridge] : []) {
            try replace(builtin.appending(path: file), with: source.appending(path: file), removeDanglingLink: true)
        }
    }

    /// Removes the game's proxy and override. The bottle setup (LibPath, placeholder) goes too
    /// when no other game in the bottle still uses the hook.
    static func uninstall(_ game: Game, crossOver: CrossOverInstall?, lastInBottle: Bool) async throws {
        guard case let .installed(proxy) = game.status else { return }
        let proxyURL = game.folder.appending(path: proxy.fileName)
        if HookFiles.isOurProxy(proxyURL) { try FileManager.default.removeItem(at: proxyURL) }
        if let crossOver {
            try? await crossOver.reg(["delete", overrideKey(game), "/v", proxy.rawValue, "/f"], in: game.bottle)
        }
        if lastInBottle {
            try? FileManager.default.removeItem(at: game.bottle.system32.appending(path: "lsfghook.dll"))
            try BottleConf(url: game.bottle.conf).removeBlock(libPathMarker)
        }
    }

    static func bottleIsSetUp(_ bottle: Bottle) -> Bool {
        BottleConf(url: bottle.conf).hasBlock(libPathMarker)
            && FileManager.default.fileExists(atPath: bottle.system32.appending(path: "lsfghook.dll").path)
    }

    private static func libPathEntry(for root: URL) -> String {
        "\"LibPath\" = \"${CX_ROOT}/lib:\(root.path)\""
    }

    static func hasStaleLegacyLibPath(in bottle: Bottle, root: URL, legacyRoot: URL) -> Bool {
        guard legacyRoot.resolvingSymlinksInPath().path != root.resolvingSymlinksInPath().path else { return false }
        return (try? BottleConf(url: bottle.conf).singleEntryBlock(libPathMarker, section: "Wine", matching: libPathEntry(for: legacyRoot))) != nil
    }

    static func setUpBottle(_ bottle: Bottle, source: URL, root: URL, legacyRoot: URL) throws {
        let conf = BottleConf(url: bottle.conf)
        if hasStaleLegacyLibPath(in: bottle, root: root, legacyRoot: legacyRoot) {
            // Recheck on the write path rather than replacing from the earlier read.
            if var block = try conf.singleEntryBlock(libPathMarker, section: "Wine", matching: libPathEntry(for: legacyRoot)) {
                block.lines[block.index] = libPathEntry(for: root)
                try block.lines.joined(separator: "\n").write(to: conf.url, atomically: true, encoding: .utf8)
            }
        } else if !conf.hasBlock(libPathMarker) {
            let text = (try? String(contentsOf: bottle.conf, encoding: .utf8)) ?? ""
            if text.split(separator: "\n").contains(where: { $0.hasPrefix("\"LibPath\"") }) { throw InstallError.otherLibPath }
            try conf.setBlock(libPathMarker, section: "Wine", lines: [libPathEntry(for: root)])
        }
        try replace(bottle.system32.appending(path: "lsfghook.dll"), with: source.appending(path: "lsfghook.placeholder.dll"))
    }

    private static func overrideKey(_ game: Game) -> String {
        "HKCU\\Software\\Wine\\AppDefaults\\\(game.exe.lastPathComponent)\\DllOverrides"
    }

    private static func replace(_ destination: URL, with source: URL, removeDanglingLink: Bool = false) throws {
        let fm = FileManager.default
        if HookFiles.fileExists(destination, includingDanglingLinks: removeDanglingLink) {
            try fm.removeItem(at: destination)
        }
        try fm.copyItem(at: source, to: destination)
    }
}
