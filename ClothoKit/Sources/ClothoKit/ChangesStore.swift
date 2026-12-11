import Combine
import Foundation

// Shared Git Changes & Diff state machine (`git.changes`, `git.diff`, `git.changes.token`),
// extracted from macOS `ChangesModel` so both Mac and iOS share identical pinning, epoch
// ordering, change-token reload, coalescing, and fallback polling semantics.

@MainActor
public final class ChangesStore: ObservableObject {
    /// The pane whose work tree is listed.
    public struct Target: Equatable, Sendable {
        public var machine: String
        /// The machine as the user knows it ("Git isn't installed on devbox.").
        public var machineName: String
        public var pane: PaneID
        public var git: PaneGit?
        /// The machine's daemon lists changes (`git.changes`).
        public var featureOn: Bool
        public var connected: Bool
        /// The machine's daemon sends the change token (`git.changes.token`, clothod 0.1.33):
        /// reloads follow the token, and nothing polls.
        public var tokenOn: Bool

        public init(machine: String, machineName: String, pane: PaneID, git: PaneGit?,
                    featureOn: Bool, connected: Bool, tokenOn: Bool = false) {
            self.machine = machine
            self.machineName = machineName
            self.pane = pane
            self.git = git
            self.featureOn = featureOn
            self.connected = connected
            self.tokenOn = tokenOn
        }
    }

    public enum ListState: Equatable, Sendable {
        /// No pane, or a machine that can't list changes.
        case none
        case notARepo
        /// The summary isn't known: the reason's words, and whether it is still being read.
        case unknown(String, pending: Bool)
        case empty
        case loading
        case loaded(GitChanges)
        case failed(String)
    }

    public enum DiffState: Equatable, Sendable {
        case none
        case loading
        case loaded(GitDiff)
        case failed(String)
        /// A file whose name can't be sent back (`diffable: false`): never asked for.
        case undiffable
    }

    public struct Selection: Equatable, Hashable, Sendable {
        public var group: GitChangeGroup
        public var path: String
        public var oldPath: String?

        public init(group: GitChangeGroup, path: String, oldPath: String? = nil) {
            self.group = group
            self.path = path
            self.oldPath = oldPath
        }
    }

    public private(set) var target: Target?
    /// The focused pane, as last told; the target unless pinned elsewhere.
    public private(set) var focused: Target?
    public private(set) var list = ListState.none
    public private(set) var selection: Selection?
    /// While a detail diff shows: a click on empty space in a list doesn't empty the selection.
    public var keepsSelection = false
    public private(set) var diff = DiffState.none
    /// False while the list stays on a work tree the focused pane isn't in.
    public var following: Bool { target?.machine == focused?.machine && target?.pane == focused?.pane }

    /// The backend of a machine, and a pane's git there (nil once the pane is gone).
    public var backend: (String) -> SessionBackend? = { _ in nil }
    public var paneGit: (String, PaneID) -> (exists: Bool, git: PaneGit?) = { _, _ in (false, nil) }
    public var now: () -> Date = Date.init
    /// Platform hook (Mac injects `{ NSApp.isActive }`, iOS injects foreground check).
    public var isAppActive: () -> Bool = { true }
    /// The seconds between two asks for the selected file's diff, at least.
    public var pollInterval: TimeInterval = 5
    /// Off in tests, which call `pollTick()` themselves.
    public var pollsByTimer = true
    /// How long summary changes are gathered before the list is read again.
    public var coalesce: TimeInterval = 0.3

    private var observers: [() -> Void] = []
    /// Called after every change of what there is to show (also triggers `ObservableObject`).
    public func observe(_ observer: @escaping () -> Void) { observers.append(observer) }
    private func changed() {
        objectWillChange.send()
        observers.forEach { $0() }
    }

    /// Whether any Changes UI is visible. Nothing is fetched otherwise; missed updates load on show.
    public var isVisible = false {
        didSet {
            guard isVisible != oldValue else { return }
            if isVisible {
                if target?.tokenOn == true {
                    revisit()
                } else if listStale { reloadList() } else if selection != nil { reloadDiff(quiet: true) }
                startPolling()
            } else {
                pollTimer?.invalidate()
                pollTimer = nil
            }
        }
    }

    private var epoch = 0
    private var listInFlight = false
    private var listQueued = false
    private var listStale = false
    private var diffInFlight = false
    private var diffQueued = false
    private var coalescing: DispatchWorkItem?
    private var pollTimer: Timer?
    public private(set) var lastDiffDuration: TimeInterval = 0
    private var lastDiffReply = Date.distantPast
    private var lastMismatch: String?
    public private(set) var listToken: String?
    public private(set) var diffToken: String?
    private var knownToken: String?

    public init() {}

    deinit {
        coalescing?.cancel()
        pollTimer?.invalidate()
    }

    private var paneToken: String? { target?.tokenOn == true ? target?.git?.changes?.token : nil }

    /// A view shows again, or the app/window came back (with the change token only): fallback for
    /// a `pane` event that never arrived.
    public func revisit() {
        guard isVisible, let target, target.tokenOn, target.featureOn, target.git != nil else { return }
        if listStale || (paneToken != nil && paneToken != listToken) {
            if !listInFlight { reloadList() }
        } else if selection != nil, !diffInFlight, !listInFlight {
            reloadDiff(quiet: true)
        }
    }

    // MARK: Target

    /// The focused pane now (every sync; cheap when nothing moved). Nil: no pane.
    public func setFocused(_ new: Target?) {
        let wasFollowing = following
        let before = target
        defer {
            if following != wasFollowing, target == before { changed() }
        }
        focused = new
        var next = new
        if let current = target, selection != nil, current.machine != new?.machine || current.pane != new?.pane {
            let sameTree = new != nil && current.machine == new?.machine && current.git?.root != nil && current.git?.root == new?.git?.root
            let there = paneGit(current.machine, current.pane)
            if !sameTree, there.exists {
                next = current
                next?.git = there.git
                if current.machine == new?.machine, let new {
                    next?.connected = new.connected
                    next?.featureOn = new.featureOn
                    next?.tokenOn = new.tokenOn
                }
            }
        }
        apply(next)
    }

    /// "Follow Pane": back to the focused pane's work tree.
    public func followAgain() {
        selection = nil
        diff = .none
        apply(focused)
        changed()
    }

    private func apply(_ new: Target?) {
        let old = target
        guard new != old else { return }
        target = new
        let moved = old?.machine != new?.machine || old?.pane != new?.pane
        if moved {
            epoch += 1
            let sameTree = old?.machine == new?.machine && old?.git?.root != nil && old?.git?.root == new?.git?.root
            if !sameTree {
                selection = nil
                diff = .none
                list = .none
            }
            (listToken, diffToken, knownToken) = (nil, nil, nil)
            coalescing?.cancel()
            resolve(reload: .now)
            startPolling()
        } else if new?.tokenOn == true, old?.tokenOn == true, old?.git?.root == new?.git?.root, old?.git?.head == new?.git?.head,
                  old?.git?.changesReason == new?.git?.changesReason, old?.connected == new?.connected, old?.featureOn == new?.featureOn,
                  let token = new?.git?.changes?.token, old?.git?.changes?.counts == new?.git?.changes?.counts {
            knownToken = token
            if token != listToken {
                resolve(reload: .soon)
            } else if selection != nil, token != diffToken {
                reloadDiff(quiet: true)
                return
            } else {
                return
            }
        } else if old?.git?.changes != new?.git?.changes || old?.git?.head != new?.git?.head || old?.git?.changesReason != new?.git?.changesReason
            || old?.git?.root != new?.git?.root {
            if old?.git?.root != new?.git?.root { (listToken, diffToken, knownToken) = (nil, nil, nil) }
            if let token = new?.git?.changes?.token, new?.tokenOn == true { knownToken = token }
            resolve(reload: .soon)
        } else if old?.connected != new?.connected || old?.featureOn != new?.featureOn {
            resolve(reload: .now)
        } else {
            return
        }
        changed()
    }

    private enum Reload { case now, soon }

    private func resolve(reload: Reload) {
        guard let target, target.featureOn else { return clear(.none) }
        guard let git = target.git else { return clear(.notARepo) }
        guard let changes = git.changes else {
            let pending = git.changesReason == "pending" || git.changesReason == nil
            return clear(.unknown(GitText.reason(git.changesReason ?? "pending", machine: target.machineName), pending: pending))
        }
        guard !changes.isEmpty else { return clear(.empty) }
        switch list {
        case .loaded, .loading: break
        default: list = .loading
        }
        switch reload {
        case .now: reloadList()
        case .soon:
            coalescing?.cancel()
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { self?.reloadList() }
            }
            coalescing = work
            DispatchQueue.main.asyncAfter(deadline: .now() + coalesce, execute: work)
        }
    }

    private func clear(_ state: ListState) {
        coalescing?.cancel()
        list = state
        selection = nil
        diff = .none
        listStale = false
    }

    // MARK: List

    /// The Refresh button: the list, then the selected file's diff.
    public func refresh() {
        guard let target, target.featureOn, target.git != nil else { return }
        if case .loaded = list {} else { list = .loading }
        reloadList()
        changed()
    }

    private func reloadList() {
        coalescing?.cancel()
        coalescing = nil
        guard let target, target.featureOn, target.git != nil else { return }
        guard isVisible else { return listStale = true }
        guard !listInFlight else { return listQueued = true }
        guard let backend = backend(target.machine) else {
            list = .failed(GitText.diffError(BackendError(code: "disconnected", message: ""), machine: target.machineName))
            return changed()
        }
        listStale = false
        listInFlight = true
        let asked = epoch
        let pane = target.pane
        let machine = target.machineName
        Task { @MainActor [weak self] in
            let result: Result<GitChanges, Error>
            do { result = .success(try await backend.gitChanges(pane, limit: nil)) } catch { result = .failure(error) }
            guard let self else { return }
            listInFlight = false
            if asked == epoch { gotList(result, machine: machine) }
            if listQueued || asked != epoch {
                listQueued = false
                reloadList()
            }
        }
    }

    private func gotList(_ result: Result<GitChanges, Error>, machine: String) {
        switch result {
        case let .success(changes):
            list = .loaded(changes)
            listToken = changes.token
            if let token = changes.token { knownToken = token }
            if let selection {
                if let file = Self.file(selection, in: changes) {
                    self.selection = Selection(group: selection.group, path: file.path, oldPath: file.oldPath)
                    if file.diffable { reloadDiff(quiet: true) } else { diff = .undiffable }
                } else {
                    self.selection = nil
                    diff = .none
                }
            }
        case let .failure(error):
            if error.gitErrorCode == .notARepo { clear(.notARepo) } else { list = .failed(GitText.diffError(error, machine: machine)) }
        }
        changed()
    }

    public static func file(_ selection: Selection, in changes: GitChanges) -> GitChangedFile? {
        let files = selection.group == .uncommitted ? changes.uncommitted.files : changes.branchChanges?.files ?? []
        return files.first { $0.path == selection.path }
    }

    public var selectedFile: GitChangedFile? {
        guard let selection, case let .loaded(changes) = list else { return nil }
        return Self.file(selection, in: changes)
    }

    public var files: [(file: GitChangedFile, group: GitChangeGroup)] {
        guard case let .loaded(changes) = list else { return [] }
        return changes.uncommitted.files.map { ($0, .uncommitted) } + (changes.branchChanges?.files ?? []).map { ($0, .branch) }
    }

    // MARK: Selection & Diff

    public func select(_ file: GitChangedFile?, group: GitChangeGroup) {
        guard let file else {
            guard selection != nil else { return }
            guard !keepsSelection else { return changed() }
            selection = nil
            diff = .none
            if !following { apply(focused) }
            return changed()
        }
        let new = Selection(group: group, path: file.path, oldPath: file.oldPath)
        guard new != selection else { return }
        selection = new
        lastMismatch = nil
        if file.diffable {
            diff = .loading
            reloadDiff(quiet: false)
        } else {
            diff = .undiffable
        }
        startPolling()
        changed()
    }

    public func step(by: Int) {
        let all = files
        guard !all.isEmpty else { return }
        let index = all.firstIndex { $0.group == selection?.group && $0.file.path == selection?.path }
        let next = min(max((index ?? -1) + by, 0), all.count - 1)
        select(all[next].file, group: all[next].group)
    }

    private func reloadDiff(quiet: Bool) {
        guard let target, let selection, isVisible, selectedFile?.diffable != false else { return }
        guard !diffInFlight else { return diffQueued = true }
        guard let backend = backend(target.machine) else {
            diff = .failed(GitText.diffError(BackendError(code: "disconnected", message: ""), machine: target.machineName))
            return changed()
        }
        diffInFlight = true
        diffToken = target.tokenOn ? knownToken ?? target.git?.changes?.token : nil
        let asked = (epoch, selection)
        let started = now()
        let machine = target.machineName
        let pane = target.pane
        Task { @MainActor [weak self] in
            let result: Result<GitDiff, Error>
            do {
                result = .success(try await backend.gitDiff(pane, path: selection.path, group: selection.group, oldPath: selection.oldPath, context: nil))
            } catch { result = .failure(error) }
            guard let self else { return }
            diffInFlight = false
            lastDiffReply = now()
            lastDiffDuration = max(0, lastDiffReply.timeIntervalSince(started))
            if asked.0 == epoch, asked.1 == self.selection { gotDiff(result, machine: machine) }
            if diffQueued || asked.1 != self.selection {
                diffQueued = false
                reloadDiff(quiet: asked.1 == self.selection)
            }
        }
    }

    private func gotDiff(_ result: Result<GitDiff, Error>, machine: String) {
        switch result {
        case let .success(new):
            let before = diff
            diff = .loaded(new)
            if !new.truncated, !new.binary, let file = selectedFile, let added = file.added, let removed = file.removed,
               added != new.added || removed != new.removed {
                let mismatch = "\(selection?.group.rawValue ?? "")|\(new.path)|\(new.added)|\(new.removed)"
                if mismatch != lastMismatch {
                    lastMismatch = mismatch
                    reloadList()
                }
            }
            if before == diff { return }
        case let .failure(error):
            diff = .failed(GitText.diffError(error, machine: machine))
            let gone = "gone|\(selection?.group.rawValue ?? "")|\(selection?.path ?? "")"
            if error.gitErrorCode == .notChanged, gone != lastMismatch {
                lastMismatch = gone
                reloadList()
            }
        }
        changed()
    }

    // MARK: Fallback Polling

    private func startPolling() {
        if target?.tokenOn == true {
            pollTimer?.invalidate()
            pollTimer = nil
            return
        }
        guard isVisible, pollTimer == nil, pollsByTimer else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.pollTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    public var nextPoll: Date { lastDiffReply.addingTimeInterval(max(pollInterval, lastDiffDuration * 10)) }

    @discardableResult
    public func pollTick() -> Bool {
        guard target?.tokenOn != true else { return false }
        guard isVisible, isAppActive(), selection != nil, selectedFile?.diffable == true, !diffInFlight, now() >= nextPoll else { return false }
        if case .loading = diff { return false }
        reloadDiff(quiet: true)
        return true
    }

    // MARK: Paths & Summaries

    public static func absolutePath(root: String, file: GitChangedFile) -> String? {
        guard file.diffable, root.hasPrefix("/"), !file.path.isEmpty, !file.path.hasPrefix("/") else { return nil }
        let parts = file.path.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains(where: { $0.isEmpty || $0 == ".." || $0 == "." }) else { return nil }
        guard !file.path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { return nil }
        return (root.hasSuffix("/") ? root : root + "/") + file.path
    }

    public static func summary(_ changes: PaneGit.Changes) -> String {
        if let branch = changes.branch { return "\(ChangeCountText.files(changes.total.files)) vs \(DiffText.display(branch.base))" }
        return changes.uncommitted.files == 1 ? "1 uncommitted file" : "\(changes.uncommitted.files) uncommitted files"
    }

    public static func breakdown(_ changes: PaneGit.Changes) -> String {
        func count(_ files: Int, _ added: Int?, _ removed: Int?) -> String {
            [ChangeCountText.files(files), ChangeCountText.lines(added: added, removed: removed)].compactMap { $0 }.joined(separator: ", ")
        }
        var parts = ["Uncommitted: \(count(changes.uncommitted.files, changes.uncommitted.added, changes.uncommitted.removed))"]
        if let branch = changes.branch {
            parts.append("On this branch, vs \(DiffText.display(branch.base)): \(count(branch.files, branch.added, branch.removed))")
        }
        return parts.joined(separator: ". ") + "."
    }
}
