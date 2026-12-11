import ClothoKit
import Foundation

// Mac Launch Restore (`CachedMachineState` + lightweight visible screen text snapshots):
// Persists the last-known workspace/tab/pane hierarchy and visible screen snapshot per machine
// in Application Support (atomic 0600 JSON, separate dev/prod path) so launch renders immediately
// before SSH connects. Live state & snapshots replace cached data seamlessly upon connection.

/// One machine's cached launch snapshot.
struct MachineLaunchSnapshot: Codable, Equatable {
    var cachedState: CachedMachineState
    /// Lightweight visible terminal text keyed by pane ID (`<= 32 KiB` per pane, up to 12 panes).
    var screenText: [String: String]

    init(cachedState: CachedMachineState, screenText: [PaneID: String] = [:]) {
        self.cachedState = cachedState
        var trimmed: [String: String] = [:]
        for (id, text) in screenText.prefix(12) where !text.isEmpty {
            let capped = text.count > 16_384 ? String(text.suffix(16_384)) : text
            trimmed[String(id)] = capped
        }
        self.screenText = trimmed
    }

    func screenSnapshot(for pane: PaneID) -> String? {
        screenText[String(pane)]
    }
}

/// Atomic 0600 disk cache for per-machine launch restore snapshots.
final class LaunchCache {
    struct StoreBlob: Codable, Equatable {
        var version: Int = 1
        var machines: [MachineKey: MachineLaunchSnapshot] = [:]
    }

    let fileURL: URL?
    private(set) var blob = StoreBlob()

    /// Uses Application Support in the running app; disabled (`nil`) inside unit tests unless a custom URL is passed.
    init(fileURL: URL? = LaunchCache.defaultURL()) {
        self.fileURL = fileURL
        if fileURL != nil { load() }
    }

    static func defaultURL() -> URL? {
        // Never touch the user's real launch cache during XCTest runs.
        if NSClassFromString("XCTestCase") != nil { return nil }
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = support.appendingPathComponent(isDevBuild ? "ClothoDev" : "Clotho", isDirectory: true)
        return dir.appendingPathComponent("launch-cache.json")
    }

    func load() {
        guard let fileURL, let data = try? Data(contentsOf: fileURL) else { return }
        if let decoded = try? JSONDecoder().decode(StoreBlob.self, from: data), decoded.version == 1 {
            blob = decoded
        }
    }

    func snapshot(for machine: MachineKey) -> MachineLaunchSnapshot? {
        blob.machines[machine]
    }

    func screenSnapshot(machine: MachineKey, pane: PaneID) -> String? {
        blob.machines[machine]?.screenSnapshot(for: pane)
    }

    func update(machine: MachineKey, state: CachedMachineState, screens: [PaneID: String]) {
        blob.machines[machine] = MachineLaunchSnapshot(cachedState: state, screenText: screens)
    }

    func remove(machine: MachineKey) {
        blob.machines.removeValue(forKey: machine)
    }

    /// Writes atomically with `0600` permissions.
    func save() {
        guard let fileURL else { return }
        let dir = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let data = try JSONEncoder().encode(blob)
            let tmp = dir.appendingPathComponent(".launch-cache-\(UUID().uuidString).tmp")
            FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600])
            _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: tmp)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            // Launch cache is strictly best-effort; never disrupt app operation.
        }
    }
}

/// Manages brief warm pane subscription retention (~15s TTL, capped to 6 recently hidden panes)
/// so switching back to a recently viewed tab renders instantaneously in 0ms without re-subscribing.
@MainActor
final class WarmPaneRetention {
    nonisolated static let defaultTTL: TimeInterval = 15
    nonisolated static let defaultMaxRetained = 6

    private struct Entry {
        let key: PaneKey
        let timer: Timer
        let onEvict: () -> Void
    }

    let ttl: TimeInterval
    let maxRetained: Int
    /// Ordered oldest-first (MRU parked at the end).
    private var entries: [Entry] = []

    init(ttl: TimeInterval = defaultTTL, maxRetained: Int = defaultMaxRetained) {
        self.ttl = ttl
        self.maxRetained = max(1, maxRetained)
    }

    var retainedKeys: [PaneKey] { entries.map(\.key) }

    func isRetained(_ key: PaneKey) -> Bool {
        entries.contains { $0.key == key }
    }

    /// Parks a hidden pane for up to `ttl` seconds. If parking exceeds `maxRetained`, the oldest
    /// parked pane is evicted immediately (calling its `onEvict`).
    func park(_ key: PaneKey, onEvict: @escaping () -> Void) {
        cancel(key)
        let timer = Timer.scheduledTimer(withTimeInterval: ttl, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.evict(key)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        entries.append(Entry(key: key, timer: timer, onEvict: onEvict))
        while entries.count > maxRetained {
            let oldest = entries.removeFirst()
            oldest.timer.invalidate()
            oldest.onEvict()
        }
    }

    /// Cancels warm retention when a pane returns on screen (keeping its live subscription intact!)
    /// or when a pane detaches permanently.
    func cancel(_ key: PaneKey) {
        guard let idx = entries.firstIndex(where: { $0.key == key }) else { return }
        let entry = entries.remove(at: idx)
        entry.timer.invalidate()
    }

    func evict(_ key: PaneKey) {
        guard let idx = entries.firstIndex(where: { $0.key == key }) else { return }
        let entry = entries.remove(at: idx)
        entry.timer.invalidate()
        entry.onEvict()
    }

    func evictAll() {
        let copy = entries
        entries.removeAll()
        for entry in copy {
            entry.timer.invalidate()
            entry.onEvict()
        }
    }
}
