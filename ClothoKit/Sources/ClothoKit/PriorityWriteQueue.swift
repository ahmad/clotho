import Foundation

/// Two-lane priority outbound frame scheduler for `ClothodBackend`.
///
/// Interactive frames (`T_INPUT`, `T_JSON`, resize, ping, etc.) ALWAYS preempt queued bulk
/// `T_FILE_DATA` frames while preserving strict FIFO order within each lane.
final class PriorityWriteQueue: @unchecked Sendable {
    enum Lane: Sendable {
        case interactive
        case bulk
    }

    private struct Entry {
        let frame: Data
        let write: @Sendable (Data) -> Void
    }

    private let lock = NSLock()
    private let dispatchQueue: DispatchQueue
    private var interactive: [Entry] = []
    private var interactiveHead = 0
    private var bulk: [Entry] = []
    private var bulkHead = 0
    private var draining = false

    init(label: String = "clotho.clothod.write") {
        self.dispatchQueue = DispatchQueue(label: label)
    }

    /// Enqueues `frame` into the given priority lane and schedules serial draining.
    func enqueue(lane: Lane, frame: Data, write: @escaping @Sendable (Data) -> Void) {
        lock.lock()
        let entry = Entry(frame: frame, write: write)
        switch lane {
        case .interactive:
            interactive.append(entry)
        case .bulk:
            bulk.append(entry)
        }
        let shouldStart = !draining
        if shouldStart { draining = true }
        lock.unlock()

        if shouldStart {
            dispatchQueue.async { [weak self] in
                self?.drain()
            }
        }
    }

    /// Drops any pending (not yet writing) frames in both lanes.
    func clearPending() {
        lock.lock()
        interactive.removeAll(keepingCapacity: false)
        interactiveHead = 0
        bulk.removeAll(keepingCapacity: false)
        bulkHead = 0
        lock.unlock()
    }

    private func nextEntry() -> Entry? {
        lock.lock()
        defer { lock.unlock() }

        if interactiveHead < interactive.count {
            let entry = interactive[interactiveHead]
            interactiveHead += 1
            if interactiveHead == interactive.count {
                interactive.removeAll(keepingCapacity: true)
                interactiveHead = 0
            } else if interactiveHead >= 64 && interactiveHead * 2 >= interactive.count {
                interactive.removeFirst(interactiveHead)
                interactiveHead = 0
            }
            return entry
        }

        if bulkHead < bulk.count {
            let entry = bulk[bulkHead]
            bulkHead += 1
            if bulkHead == bulk.count {
                bulk.removeAll(keepingCapacity: true)
                bulkHead = 0
            } else if bulkHead >= 64 && bulkHead * 2 >= bulk.count {
                bulk.removeFirst(bulkHead)
                bulkHead = 0
            }
            return entry
        }

        draining = false
        return nil
    }

    private func drain() {
        while let entry = nextEntry() {
            entry.write(entry.frame)
        }
    }
}
