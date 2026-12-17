import ClothoKit
import CoreGraphics
import Foundation

// Unified View model: Workspaces, Tabs, Split Panes, File Previews (HTML/Markdown/code/images/PDFs),
// and Git Diffs are all composed from one recursive VS Code–style View tree that can span multiple
// machines and multiple peer windows.
//
// `clothod` remains the PTY/agent/git/file host per machine with zero breaking protocol changes;
// `ViewStore` maps live daemon panes into `.terminal` Views and lets the user freely combine them
// with other machines' terminals, file previews, and diffs in any tab group, split, sidebar entry,
// or popped-out window.

typealias ViewID = UUID
typealias ViewGroupID = UUID
typealias RootViewID = UUID
typealias ViewSplitID = UUID
typealias ClothoWindowID = UUID

/// What a single leaf View displays.
enum ViewContent: Codable, Equatable, Hashable, Sendable {
    case terminal(machine: MachineKey, pane: PaneID)
    case filePreview(machine: MachineKey, path: String, line: Int?)
    case diff(machine: MachineKey, repoRoot: String, path: String?)

    var machine: MachineKey {
        switch self {
        case .terminal(let m, _), .filePreview(let m, _, _), .diff(let m, _, _):
            return m
        }
    }

    var terminalKey: PaneKey? {
        if case let .terminal(machine, pane) = self {
            return PaneKey(machine: machine, pane: pane)
        }
        return nil
    }

    var defaultTitle: String {
        switch self {
        case .terminal:
            return "Terminal"
        case .filePreview(_, let path, _):
            return URL(fileURLWithPath: path).lastPathComponent
        case .diff(_, let repoRoot, let path):
            if let path, !path.isEmpty {
                return "\(URL(fileURLWithPath: path).lastPathComponent) (Diff)"
            }
            return "\(URL(fileURLWithPath: repoRoot).lastPathComponent) Changes"
        }
    }

    var iconSymbol: String {
        switch self {
        case .terminal:
            return "terminal"
        case .filePreview(_, let path, _):
            switch FilePreviewKind.classify(path: path) {
            case .html: return "globe"
            case .markdown: return "doc.richtext"
            case .svg, .image: return "photo"
            case .pdf: return "doc.text.magnifyingglass"
            case .code: return "chevron.left.forwardslash.chevron.right"
            case .binary: return "doc"
            }
        case .diff:
            return "square.and.pencil"
        }
    }
}

/// One leaf View (terminal, file/HTML/Markdown preview, or Git diff).
struct ViewItem: Codable, Equatable, Sendable {
    var id: ViewID
    var customTitle: String?
    var content: ViewContent

    init(id: ViewID = ViewID(), customTitle: String? = nil, content: ViewContent) {
        self.id = id
        self.customTitle = customTitle
        self.content = content
    }
}

/// A split cell holding 1 or more Views as tabs.
struct ViewGroup: Codable, Equatable, Sendable {
    var id: ViewGroupID
    var views: [ViewID]
    var activeView: ViewID

    init(id: ViewGroupID = ViewGroupID(), views: [ViewID], activeView: ViewID? = nil) {
        self.id = id
        self.views = views
        self.activeView = activeView ?? views.first ?? ViewID()
    }
}

/// Where a dragged View or ViewGroup lands inside a target `ViewGroup`.
enum ViewDropZone: Equatable, Sendable {
    case center
    case left
    case right
    case top
    case bottom

    var splitDirection: Direction? {
        switch self {
        case .left: return .left
        case .right: return .right
        case .top: return .up
        case .bottom: return .down
        case .center: return nil
        }
    }

    /// VS Code–style 5-zone hit test inside a group's bounds (flipped or non-flipped handled via `isFlipped`).
    /// Outer 25% edges split along the nearest edge; inner 50% merges as a tab.
    static func zone(at point: CGPoint, in rect: CGRect, isFlipped: Bool = true) -> ViewDropZone {
        guard rect.width > 1, rect.height > 1 else { return .center }
        let nx = (point.x - rect.minX) / rect.width
        let rawY = (point.y - rect.minY) / rect.height
        let ny = isFlipped ? rawY : (1.0 - rawY)
        let edge: CGFloat = 0.25

        let dLeft = nx
        let dRight = 1.0 - nx
        let dTop = ny
        let dBottom = 1.0 - ny
        let nearest = min(min(dLeft, dRight), min(dTop, dBottom))
        guard nearest < edge else { return .center }
        if nearest == dLeft { return .left }
        if nearest == dRight { return .right }
        if nearest == dTop { return .top }
        return .bottom
    }

    /// Preview highlight rect for this drop zone within `rect`.
    func highlightRect(in rect: CGRect, isFlipped: Bool = true) -> CGRect {
        switch self {
        case .center:
            return rect.insetBy(dx: 4, dy: 4)
        case .left:
            return CGRect(x: rect.minX, y: rect.minY, width: rect.width * 0.5, height: rect.height)
        case .right:
            return CGRect(x: rect.minX + rect.width * 0.5, y: rect.minY, width: rect.width * 0.5, height: rect.height)
        case .top:
            let y = isFlipped ? rect.minY : rect.minY + rect.height * 0.5
            return CGRect(x: rect.minX, y: y, width: rect.width, height: rect.height * 0.5)
        case .bottom:
            let y = isFlipped ? rect.minY + rect.height * 0.5 : rect.minY
            return CGRect(x: rect.minX, y: y, width: rect.width, height: rect.height * 0.5)
        }
    }
}

/// Computed geometry for a `ViewLayout` split tree inside a bounding rect.
struct ViewLayoutFrames: Equatable, Sendable {
    struct Divider: Equatable, Sendable {
        let id: ViewSplitID
        let axis: Axis
        let rect: CGRect
        let container: CGRect
    }

    var groups: [ViewGroupID: CGRect] = [:]
    var dividers: [Divider] = []
}

/// Split tree inside a `RootView`: either one `ViewGroup` or a binary horizontal/vertical split.
indirect enum ViewLayout: Codable, Equatable, Sendable {
    case group(ViewGroupID)
    case split(id: ViewSplitID, axis: Axis, ratio: Double, a: ViewLayout, b: ViewLayout)

    static let ratioRange: ClosedRange<Double> = 0.10...0.90

    /// All group IDs in reading order (left-to-right, top-to-bottom).
    var groups: [ViewGroupID] {
        switch self {
        case .group(let id): return [id]
        case .split(_, _, _, let a, let b): return a.groups + b.groups
        }
    }

    func contains(_ groupID: ViewGroupID) -> Bool {
        switch self {
        case .group(let id): return id == groupID
        case .split(_, _, _, let a, let b): return a.contains(groupID) || b.contains(groupID)
        }
    }

    func ratio(of splitID: ViewSplitID) -> Double? {
        switch self {
        case .group: return nil
        case .split(let id, _, let r, let a, let b):
            if id == splitID { return r }
            return a.ratio(of: splitID) ?? b.ratio(of: splitID)
        }
    }

    func settingRatio(_ ratio: Double, for splitID: ViewSplitID) -> ViewLayout {
        let clamped = min(max(ratio, Self.ratioRange.lowerBound), Self.ratioRange.upperBound)
        switch self {
        case .group:
            return self
        case .split(let id, let axis, let old, let a, let b):
            if id == splitID {
                return .split(id: id, axis: axis, ratio: clamped, a: a, b: b)
            }
            return .split(id: id, axis: axis, ratio: old,
                          a: a.settingRatio(clamped, for: splitID),
                          b: b.settingRatio(clamped, for: splitID))
        }
    }

    /// Replaces `target` with a split containing `target` and `newGroup` positioned on `direction`.
    func splitting(_ target: ViewGroupID, with newGroup: ViewGroupID, direction: Direction, ratio: Double = 0.5) -> ViewLayout {
        switch self {
        case .group(let id):
            guard id == target else { return self }
            let splitID = ViewSplitID()
            if direction.newPaneIsSecond {
                return .split(id: splitID, axis: direction.axis, ratio: ratio, a: .group(id), b: .group(newGroup))
            } else {
                return .split(id: splitID, axis: direction.axis, ratio: ratio, a: .group(newGroup), b: .group(id))
            }
        case .split(let id, let axis, let r, let a, let b):
            return .split(id: id, axis: axis, ratio: r,
                          a: a.splitting(target, with: newGroup, direction: direction, ratio: ratio),
                          b: b.splitting(target, with: newGroup, direction: direction, ratio: ratio))
        }
    }

    /// Removes `target`, collapsing its parent split to the surviving sibling (or returning `nil` if empty).
    func removing(_ target: ViewGroupID) -> ViewLayout? {
        switch self {
        case .group(let id):
            return id == target ? nil : self
        case .split(let id, let axis, let r, let a, let b):
            let newA = a.removing(target)
            let newB = b.removing(target)
            switch (newA, newB) {
            case (nil, nil): return nil
            case (let surviving?, nil), (nil, let surviving?): return surviving
            case (let sa?, let sb?): return .split(id: id, axis: axis, ratio: r, a: sa, b: sb)
            }
        }
    }

    /// Computes exact non-overlapping rectangles for every group and divider inside `rect` (flipped top-left coords).
    func frames(in rect: CGRect, divider: CGFloat = 1) -> ViewLayoutFrames {
        var out = ViewLayoutFrames()
        layout(in: rect, divider: divider, out: &out)
        return out
    }

    private func layout(in rect: CGRect, divider: CGFloat, out: inout ViewLayoutFrames) {
        switch self {
        case .group(let id):
            out.groups[id] = rect
        case .split(let id, let axis, let ratio, let a, let b):
            let clamped = min(max(ratio, Self.ratioRange.lowerBound), Self.ratioRange.upperBound)
            switch axis {
            case .horizontal:
                let avail = max(0, rect.width - divider)
                let aw = (avail * clamped).rounded()
                let bw = max(0, avail - aw)
                let aRect = CGRect(x: rect.minX, y: rect.minY, width: aw, height: rect.height)
                let divRect = CGRect(x: aRect.maxX, y: rect.minY, width: divider, height: rect.height)
                let bRect = CGRect(x: divRect.maxX, y: rect.minY, width: bw, height: rect.height)
                out.dividers.append(.init(id: id, axis: .horizontal, rect: divRect, container: rect))
                a.layout(in: aRect, divider: divider, out: &out)
                b.layout(in: bRect, divider: divider, out: &out)
            case .vertical:
                let avail = max(0, rect.height - divider)
                let ah = (avail * clamped).rounded()
                let bh = max(0, avail - ah)
                let aRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: ah)
                let divRect = CGRect(x: rect.minX, y: aRect.maxY, width: rect.width, height: divider)
                let bRect = CGRect(x: rect.minX, y: divRect.maxY, width: rect.width, height: bh)
                out.dividers.append(.init(id: id, axis: .vertical, rect: divRect, container: rect))
                a.layout(in: aRect, divider: divider, out: &out)
                b.layout(in: bRect, divider: divider, out: &out)
            }
        }
    }
}

/// Origin link back to a daemon workspace so initial hydration never duplicates existing workspaces.
struct DaemonWorkspaceOrigin: Codable, Equatable, Hashable, Sendable {
    var machine: MachineKey
    var workspace: WorkspaceID
}

/// A top-level View shown in the Sidebar (or standalone in a popped-out Window).
struct RootView: Codable, Equatable, Sendable {
    var id: RootViewID
    var customTitle: String?
    var color: WorkspaceHighlight?
    var layout: ViewLayout
    var focusedGroup: ViewGroupID
    var maximizedGroup: ViewGroupID?
    var pinnedToSidebar: Bool
    var sourceWorkspace: DaemonWorkspaceOrigin?

    init(id: RootViewID = RootViewID(), customTitle: String? = nil, color: WorkspaceHighlight? = nil,
         layout: ViewLayout, focusedGroup: ViewGroupID, maximizedGroup: ViewGroupID? = nil,
         pinnedToSidebar: Bool = true, sourceWorkspace: DaemonWorkspaceOrigin? = nil) {
        self.id = id
        self.customTitle = customTitle
        self.color = color
        self.layout = layout
        self.focusedGroup = focusedGroup
        self.maximizedGroup = maximizedGroup
        self.pinnedToSidebar = pinnedToSidebar
        self.sourceWorkspace = sourceWorkspace
    }
}

/// Persisted state for one peer Clotho window.
struct ClothoWindowState: Codable, Equatable, Sendable {
    var id: ClothoWindowID
    var activeRoot: RootViewID
    var sidebarVisible: Bool
    var frame: CGRect?

    init(id: ClothoWindowID = ClothoWindowID(), activeRoot: RootViewID, sidebarVisible: Bool = true, frame: CGRect? = nil) {
        self.id = id
        self.activeRoot = activeRoot
        self.sidebarVisible = sidebarVisible
        self.frame = frame
    }
}

/// Snapshot persisted to disk (`views-layout.json`).
struct ViewStoreSnapshot: Codable, Equatable, Sendable {
    static let currentVersion = 1
    var version: Int = currentVersion
    var views: [ViewItem]
    var groups: [ViewGroup]
    var roots: [RootView]
    var sidebarOrder: [RootViewID]
    var windows: [ClothoWindowState]
}
