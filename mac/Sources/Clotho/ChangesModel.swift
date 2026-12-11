import AppKit
import ClothoKit

// macOS alias over shared `ClothoKit.ChangesStore` (extracted in Phase 2 so Mac and iOS share the
// exact same pinning, change-token, coalescing, and epoch ordering state machine).
typealias ChangesModel = ChangesStore
