import ClothoKit
import CryptoKit
import Foundation
import Security
import UserNotifications

// Shared by the app and the notification service extension (docs/push.md): the phone's push key, HPKE
// decryption via ClothoKit's `PushEnvelope` / `PushAlertPayload` / `PushClearPayload`, and notification copy &
// categories. MUST NOT reference `UserDefaults` (ClothoNotify's PrivacyInfo.xcprivacy declares none).

/// The X25519 key machines encrypt alerts to. Made once, kept in the Keychain group the app shares with
/// the extension, readable after first unlock (alerts arrive while the phone is locked), never synced.
enum PushKey {
    /// "<team>.nyc.amin.clotho.shared", the group in the entitlements. The team prefix comes from the bundle's
    /// Info.plist (`AppIdentifierPrefix`, set from the build setting of that name), so no team ID is in the
    /// source. Nil in a build without a team: the key then lives in the app's own group, as without the
    /// push entitlements.
    static let accessGroup: String? = sharedGroup(prefix: Bundle.main.object(forInfoDictionaryKey: "AppIdentifierPrefix") as? String)

    /// The shared group for an app identifier prefix ("ABCDE12345."); nil for a missing, empty or unexpanded one.
    static func sharedGroup(prefix: String?) -> String? {
        guard let prefix, prefix.count > 1, prefix.hasSuffix("."), !prefix.contains("$(") else { return nil }
        return prefix + "nyc.amin.clotho.shared"
    }
    private static let service = "nyc.amin.clotho.push-key"
    private static let account = "x25519"

    static func privateKey(create: Bool) -> Curve25519.KeyAgreement.PrivateKey? {
        if let data = read(group: accessGroup) ?? read(group: nil) {
            return try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: data)
        }
        guard create else { return nil }
        let key = Curve25519.KeyAgreement.PrivateKey()
        // Without the shared group (a build without the push entitlements) the app keeps the key alone,
        // and alerts show their generic text.
        guard store(key.rawRepresentation, group: accessGroup) || store(key.rawRepresentation, group: nil) else { return nil }
        return key
    }

    private static func query(group: String?) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if let group { q[kSecAttrAccessGroup as String] = group }
        return q
    }

    private static func read(group: String?) -> Data? {
        var q = query(group: group)
        q[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    private static func store(_ data: Data, group: String?) -> Bool {
        var item = query(group: group)
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecAttrSynchronizable as String] = false
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}

/// Cached/decrypted alert preview attached to local & push notifications for immediate deep-link staging
/// while SSH/Tailnet reconnects.
struct AlertPreview: Equatable, Sendable {
    var title: String
    var subtitle: String
    var body: String
    var kind: String?
    var state: String?
    var machineName: String?
    var requestID: String?
    var reqKind: PermissionRequestKind?
    var questions: [AskQuestion]
    var choices: [String]

    init(title: String, subtitle: String = "", body: String = "", kind: String? = nil, state: String? = nil,
         machineName: String? = nil, requestID: String? = nil, reqKind: PermissionRequestKind? = nil,
         questions: [AskQuestion] = [], choices: [String] = []) {
        self.title = title
        self.subtitle = subtitle
        self.body = body
        self.kind = kind
        self.state = state
        self.machineName = machineName
        self.requestID = requestID
        self.reqKind = reqKind
        self.questions = questions
        self.choices = choices
    }

    init?(userInfo: [AnyHashable: Any], fallbackTitle: String = "", fallbackSubtitle: String = "", fallbackBody: String = "") {
        let title = (userInfo["previewTitle"] as? String) ?? fallbackTitle
        let subtitle = (userInfo["previewSubtitle"] as? String) ?? fallbackSubtitle
        let body = (userInfo["previewBody"] as? String) ?? fallbackBody
        let decodedQuestions = Self.decodeQuestions(from: userInfo["qs"])
        guard !title.isEmpty || !body.isEmpty || !decodedQuestions.isEmpty else { return nil }
        self.title = title
        self.subtitle = subtitle
        self.body = body
        self.kind = userInfo["kind"] as? String
        self.state = userInfo["state"] as? String
        self.machineName = userInfo["machineName"] as? String
        self.requestID = userInfo["request"] as? String
        self.reqKind = PermissionRequestKind.fromPushCode(userInfo["rk"] as? String)
            ?? (decodedQuestions.isEmpty ? nil : .question)
        self.questions = decodedQuestions
        self.choices = (userInfo["choices"] as? [String]) ?? []
    }

    /// True when this preview carries a structured multiple-choice question ready for instant `QuestionAnswerSheet`.
    var isStructuredQuestion: Bool {
        guard let requestID, !requestID.isEmpty else { return false }
        return reqKind == .question && !questions.isEmpty
    }

    /// Encodes `[AskQuestion]` into a property-list-safe UTF-8 JSON string for `UNNotificationContent.userInfo`.
    static func encodeQuestions(_ questions: [AskQuestion]) -> String? {
        guard !questions.isEmpty,
              let data = try? JSONEncoder().encode(questions),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return json
    }

    /// Decodes `[AskQuestion]` from `userInfo["qs"]` (accepts UTF-8 JSON `String` or raw `Data`).
    static func decodeQuestions(from raw: Any?) -> [AskQuestion] {
        let data: Data?
        if let str = raw as? String {
            data = Data(str.utf8)
        } else if let rawData = raw as? Data {
            data = rawData
        } else {
            data = nil
        }
        guard let data, let decoded = try? JSONDecoder().decode([AskQuestion].self, from: data) else { return [] }
        return decoded
    }
}

/// Single-pass HPKE primitives for v1/v2 alerts and v2 `/v1/clear` silent clears (docs/push.md).
enum PushCrypto {
    static let info = Data("clotho push v1".utf8)
    static let suite = HPKE.Ciphersuite(kem: .Curve25519_HKDF_SHA256, kdf: .HKDF_SHA256, aead: .chaChaPoly)
    /// X25519's encapsulated key, in front of the ciphertext.
    static let encLength = 32

    /// Extracts the HPKE AAD collapse ID: prefers top-level `cid` (new relay), falling back to
    /// `content.threadIdentifier` (older relay).
    static func collapseID(from content: UNNotificationContent) -> String {
        if let cid = content.userInfo["cid"] as? String, !cid.isEmpty { return cid }
        return content.threadIdentifier
    }

    /// Extracts top-level `cid` from a background remote notification's `userInfo`.
    static func collapseID(from userInfo: [AnyHashable: Any]) -> String? {
        guard let cid = userInfo["cid"] as? String, !cid.isEmpty else { return nil }
        return cid
    }

    /// Opens `base64(enc || ct)`; the collapse ID is the associated data.
    static func openData(_ ciphertext: String, collapseID: String, key: Curve25519.KeyAgreement.PrivateKey) throws -> Data {
        guard let data = Data(base64Encoded: ciphertext), data.count > encLength else { throw CocoaError(.coderInvalidValue) }
        var recipient = try HPKE.Recipient(privateKey: key, ciphersuite: suite, info: info,
                                           encapsulatedKey: data.prefix(encLength))
        return try recipient.open(data.dropFirst(encLength), authenticating: Data(collapseID.utf8))
    }

    /// Decrypts once and decodes into a `ClothoKit.PushEnvelope` (`.alert` or `.clear`).
    /// Falls back to decoding a v1 `PushAlert` from the same already-decrypted bytes if a synthetic payload omits `t`
    /// (real `clothod` always sends `t`). HPKE decryption runs strictly once.
    static func openEnvelope(_ ciphertext: String, collapseID: String, key: Curve25519.KeyAgreement.PrivateKey) throws -> PushEnvelope {
        let plaintext = try openData(ciphertext, collapseID: collapseID, key: key)
        do {
            return try PushEnvelope.decode(from: plaintext)
        } catch DecodingError.keyNotFound(let codingKey, _) where codingKey.stringValue == "t" {
            let legacy = try JSONDecoder().decode(PushAlert.self, from: plaintext)
            return .alert(legacy.payload)
        }
    }

    /// Seals any JSON-encodable push payload (for tests and `-PushSelfTest`).
    static func seal<T: Encodable>(_ value: T, collapseID: String, to key: Curve25519.KeyAgreement.PublicKey) throws -> String {
        var sender = try HPKE.Sender(recipientKey: key, ciphersuite: suite, info: info)
        let ct = try sender.seal(try JSONEncoder().encode(value), authenticating: Data(collapseID.utf8))
        return (sender.encapsulatedKey + ct).base64EncodedString()
    }
}

extension PushAlertPayload {
    /// Renders this alert payload via ClothoKit's `AgentNotice`, preserving v1 plain-text fallback for non-coding
    /// agents when `src` is absent and tab fallback when neither message nor prompt is present.
    func renderedNotice(machineName name: String) -> AgentNotice {
        let fallbackPlainText = source == nil && !AgentKind.of(kind).isCodingAgent
        var rendered: AgentNotice
        if fallbackPlainText {
            let usedPlaceTitle = tab != nil
                && AgentNotice.placeTitle(state: state, needsUser: needsUser, workspace: workspace, tab: tab) != nil
            rendered = AgentNotice(
                kind: kind,
                state: state,
                machine: name,
                workspace: workspace,
                project: project,
                duration: duration,
                result: message.isEmpty ? nil : message,
                tool: tool,
                toolInput: toolInput,
                fallback: prompt ?? tab,
                summary: summary,
                needsUser: needsUser,
                tab: tab,
                plainText: true,
                gitChanges: gitChanges,
                includeAgentInSubtitle: usedPlaceTitle
            )
            if let batch {
                let extra = batch.filter { $0.pane != pane }.count
                if extra > 0 {
                    if rendered.body.isEmpty {
                        rendered.body = extra == 1 ? "1 more finished" : "\(extra) more finished"
                    } else {
                        let suffix = extra == 1 ? " (+1 more finished)" : " (+\(extra) more finished)"
                        let room = max(0, AgentNotice.bodyLimit - suffix.count)
                        rendered.body = AgentNotice.clip(rendered.body, to: room) + suffix
                    }
                }
            }
        } else {
            rendered = notice(machineName: name)
            if rendered.body.isEmpty, let tab, !tab.isEmpty {
                let text = drawsPlainText ? AgentNotice.plainLine(tab) : PlainText.oneLine(tab)
                rendered.body = AgentNotice.clip(text, to: AgentNotice.bodyLimit)
            }
        }
        return rendered
    }
}

/// What a machine encrypts into an alert (docs/push.md): wraps ClothoKit's `PushAlertPayload` / `PushEnvelope`
/// for single-pass decryption in both `ClothoNotify` and the app.
struct PushAlert: Codable, Equatable, Sendable {
    var v: Int
    /// The label the app registered with (`PushLabel`).
    var m: String
    var p: UInt64
    var k: String
    var s: String
    var msg: String?
    var t: Double?
    /// Workspace name and id, and the project.
    var w: String?
    var wid: UInt64?
    /// The Tab's title as the apps show it.
    var tb: String?
    var pj: String?
    /// The first line of the prompt the user typed for this turn.
    var q: String?
    /// A wait: the last tool the turn used and its key input ("Bash", "npm test").
    var tool: String?
    var cmd: String?
    /// Done and error: seconds since the turn started.
    var d: Double?
    /// A permission request's id (clothod 0.1.13): the alert can answer it with Allow or Deny.
    var rq: String?
    /// A short summary of `msg` by a small model (clothod 0.1.29): the body when it's there.
    var sm: String?
    /// The agent's `needs_user`.
    var nu: Bool?
    // v2 (`alerts.v2`, clothod 0.1.34+) fields:
    var tr: String?
    var src: String?
    var replyable: Bool?
    /// The text is plain by contract (the payload's `plainText`, clothod 0.1.39): shown as typed.
    var pt: Bool?
    var gc: String?
    var choices: [String]?
    var rk: String?
    var qs: [CompactQuestion]?
    var ny: [UInt64]?
    var batch: [PushBatchItem]?

    struct CompactOption: Codable, Equatable, Sendable {
        var l: String
        var d: String?
    }

    struct CompactQuestion: Codable, Equatable, Sendable {
        var q: String
        var h: String?
        var ms: Bool?
        var o: [CompactOption]?
    }

    init(v: Int = 1, m: String, p: UInt64, k: String, s: String, msg: String? = nil, t: Double? = nil,
         w: String? = nil, wid: UInt64? = nil, tb: String? = nil, pj: String? = nil, q: String? = nil,
         tool: String? = nil, cmd: String? = nil, d: Double? = nil, rq: String? = nil, sm: String? = nil,
         nu: Bool? = nil, tr: String? = nil, src: String? = nil, replyable: Bool? = nil, gc: String? = nil,
         choices: [String]? = nil, rk: String? = nil, questions: [AskQuestion]? = nil, ny: [UInt64]? = nil,
         batch: [PushBatchItem]? = nil, pt: Bool? = nil) {
        self.v = v; self.m = m; self.p = p; self.k = k; self.s = s; self.msg = msg; self.t = t
        self.w = w; self.wid = wid; self.tb = tb; self.pj = pj; self.q = q; self.tool = tool; self.cmd = cmd
        self.d = d; self.rq = rq; self.sm = sm; self.nu = nu
        self.tr = tr; self.src = src; self.replyable = replyable; self.pt = pt; self.gc = gc
        self.choices = choices; self.rk = rk
        if let questions, !questions.isEmpty {
            self.qs = questions.map { item in
                CompactQuestion(
                    q: item.question,
                    h: item.header,
                    ms: item.multiSelect ? true : nil,
                    o: item.options.map { CompactOption(l: $0.label, d: $0.description) }
                )
            }
        } else {
            self.qs = nil
        }
        self.ny = ny; self.batch = batch
    }

    init(payload: PushAlertPayload) {
        self.init(
            v: payload.version, m: payload.machine, p: payload.pane, k: payload.kind, s: payload.state,
            msg: payload.message.isEmpty ? nil : payload.message, t: payload.timestamp,
            w: payload.workspace, wid: payload.workspaceID, tb: payload.tab, pj: payload.project,
            q: payload.prompt, tool: payload.tool, cmd: payload.toolInput, d: payload.duration,
            rq: payload.requestID, sm: payload.summary, nu: payload.needsUser, tr: payload.tierCode,
            src: payload.source, replyable: payload.replyable, gc: payload.gitChanges,
            choices: payload.choices, rk: payload.reqKind?.pushCode, questions: payload.questions,
            ny: payload.needsYouPanes, batch: payload.batch, pt: payload.plainText
        )
    }

    var payload: PushAlertPayload {
        let decodedQuestions: [AskQuestion]? = qs.map { compact in
            compact.map { item in
                AskQuestion(
                    question: item.q,
                    header: item.h,
                    multiSelect: item.ms ?? false,
                    options: (item.o ?? []).map { AskQuestionOption(label: $0.l, description: $0.d) }
                )
            }
        }
        return PushAlertPayload(
            version: v, machine: m, pane: p, kind: k, state: s, message: msg ?? "", timestamp: t ?? 0,
            workspace: w, workspaceID: wid, tab: tb, project: pj, prompt: q, tool: tool, toolInput: cmd,
            requestID: rq, duration: d, summary: sm, needsUser: nu, tierCode: tr, source: src,
            replyable: replyable, gitChanges: gc, choices: choices,
            reqKind: PermissionRequestKind.fromPushCode(rk), questions: decodedQuestions,
            needsYouPanes: ny, batch: batch, plainText: pt
        )
    }

    func notice(machine name: String) -> AgentNotice {
        payload.renderedNotice(machineName: name)
    }

    static let info = PushCrypto.info
    static let suite = PushCrypto.suite
    static let encLength = PushCrypto.encLength

    /// Opens `base64(enc || ct)`; the collapse id is the associated data.
    static func open(_ ciphertext: String, collapseID: String, key: Curve25519.KeyAgreement.PrivateKey) throws -> PushAlert {
        try JSONDecoder().decode(PushAlert.self, from: try openData(ciphertext, collapseID: collapseID, key: key))
    }

    /// The record's bytes as the machine sealed them (JSON, padded to 1024 bytes by clothod).
    static func openData(_ ciphertext: String, collapseID: String, key: Curve25519.KeyAgreement.PrivateKey) throws -> Data {
        try PushCrypto.openData(ciphertext, collapseID: collapseID, key: key)
    }

    /// Single-pass decryption returning BOTH the mutated notification content AND the decoded `PushAlertPayload`
    /// so `NotificationService` never decrypts twice.
    static func decryptWithPayload(
        _ content: UNNotificationContent,
        key: Curve25519.KeyAgreement.PrivateKey?
    ) -> (content: UNMutableNotificationContent, payload: PushAlertPayload, target: (machine: UUID, name: String))? {
        let cid = PushCrypto.collapseID(from: content)
        guard !cid.isEmpty,
              let ciphertext = content.userInfo["e"] as? String,
              let key,
              case .alert(let payload)? = try? PushCrypto.openEnvelope(ciphertext, collapseID: cid, key: key),
              let target = PushLabel.parse(payload.machine),
              PushLabel.collapseID(label: payload.machine, pane: payload.pane) == cid,
              let out = content.mutableCopy() as? UNMutableNotificationContent else { return nil }

        let notice = payload.renderedNotice(machineName: target.name)
        AlertText.apply(notice, state: payload.state, needsUser: payload.needsUser, workspace: payload.workspace,
                        tab: payload.tab, to: out)

        // Interruption level & sound: Tier-1 action is time-sensitive, silent review is passive, active review is active.
        let tier = payload.tier
        switch tier {
        case .action:
            out.interruptionLevel = .timeSensitive
        case .review:
            let silentFromRelay = content.sound == nil || content.interruptionLevel == .passive
            let silentLegacy = payload.tierCode == nil && payload.state == "done" && payload.needsUser == false
            if silentFromRelay || silentLegacy {
                out.interruptionLevel = .passive
                out.sound = nil
            } else {
                out.interruptionLevel = .active
                out.sound = content.sound ?? .default
            }
        case .passive:
            out.interruptionLevel = .passive
            out.sound = nil
        }

        // Canonical thread identifier: `<machineID>/<workspaceID>`, falling back to workspace name for older daemons.
        if payload.workspaceID != nil {
            out.threadIdentifier = AlertCoordinator.threadIdentifier(machine: target.machine.uuidString, workspaceID: payload.workspaceID)
        } else {
            out.threadIdentifier = AlertText.thread(machine: target.machine, workspace: payload.workspace)
        }

        var info = out.userInfo
        info.removeValue(forKey: "e")
        info.removeValue(forKey: "cid")
        info["machine"] = target.machine.uuidString
        info["machineName"] = target.name
        info["pane"] = NSNumber(value: payload.pane)
        info["tier"] = tier.rawValue
        info["kind"] = payload.kind
        info["state"] = payload.state
        info["previewTitle"] = out.title
        info["previewSubtitle"] = out.subtitle
        info["previewBody"] = out.body
        if let rq = payload.requestID, !rq.isEmpty, payload.state == "waiting" {
            info["request"] = rq
            info["rk"] = payload.effectiveReqKind.pushCode
        } else if let rk = payload.reqKind {
            info["rk"] = rk.pushCode
        }
        if let questions = payload.questions, !questions.isEmpty,
           let encoded = AlertPreview.encodeQuestions(questions) {
            info["qs"] = encoded
        }
        if let choices = payload.choices, !choices.isEmpty { info["choices"] = choices }
        out.userInfo = info

        out.categoryIdentifier = AlertActions.category(for: payload)
        return (out, payload, target)
    }

    /// The notification as it should show: the relay's generic content with the alert's text, grouped by
    /// machine/workspace and routed to the pane on tap like the app's own notifications. Nil if it can't be opened.
    static func decrypt(_ content: UNNotificationContent, key: Curve25519.KeyAgreement.PrivateKey?) -> UNNotificationContent? {
        decryptWithPayload(content, key: key)?.content
    }

    /// What clothod does, for tests and the "Send test alert" check.
    static func seal(_ alert: PushAlert, collapseID: String, to key: Curve25519.KeyAgreement.PublicKey) throws -> String {
        try PushCrypto.seal(alert, collapseID: collapseID, to: key)
    }
}

/// The `label` the app registers with each machine, echoed back in its alerts: the machine's id in the app
/// and its name, so the extension can say where an alert comes from without the app's data.
enum PushLabel {
    static func make(machine: UUID, name: String) -> String {
        machine.uuidString + " " + String(name.prefix(60))
    }

    static func parse(_ label: String) -> (machine: UUID, name: String)? {
        guard let space = label.firstIndex(of: " "), let id = UUID(uuidString: String(label[..<space])) else { return nil }
        return (id, String(label[label.index(after: space)...]))
    }

    /// Alerts for one pane replace each other: the push's `apns-collapse-id` and the app's own
    /// foreground notification share this identifier. First 32 hex digits of SHA-256(label + "/" + pane).
    static func collapseID(label: String, pane: UInt64) -> String {
        SHA256.hash(data: Data("\(label)/\(pane)".utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// AAD and collapse ID for encrypted `/v1/clear` background pushes: first 32 hex digits of
    /// SHA-256(label + "/clear").
    static func clearCollapseID(label: String) -> String {
        SHA256.hash(data: Data("\(label)/clear".utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

/// Pure matching helpers for clearing delivered notifications across both remote APNs pushes (keyed by
/// `userInfo["machine"]`/`userInfo["pane"]`) and local notifications (keyed by collapse ID or canonical ID).
enum DeliveredAlertMatcher {
    /// Returns identifiers of delivered notifications on `machine` whose pane is NOT in `keepPanes`
    /// (excluding `exceptPane` when a fresh alert for that pane is arriving).
    /// When `tier1Only` is true (NSE `ny` piggyback reconciliation, where `ny` only carries Tier-1 action
    /// panes), delivered Tier-2 `review` notifications on other panes are preserved.
    static func staleIdentifiers(
        delivered: [(identifier: String, userInfo: [AnyHashable: Any])],
        machine: UUID,
        keepPanes: Set<UInt64>,
        exceptPane: UInt64? = nil,
        tier1Only: Bool = false
    ) -> [String] {
        let machineID = machine.uuidString
        return delivered.compactMap { item in
            if let itemMachine = item.userInfo["machine"] as? String,
               let pane = (item.userInfo["pane"] as? NSNumber)?.uint64Value {
                guard itemMachine == machineID else { return nil }
                if let exceptPane, pane == exceptPane { return nil }
                if tier1Only && (item.userInfo["tier"] as? String) == AlertTier.review.rawValue { return nil }
                return keepPanes.contains(pane) ? nil : item.identifier
            }
            if let key = AlertCoordinator.parseNotificationIdentifier(item.identifier),
               key.machine == machineID {
                if let exceptPane, key.pane == exceptPane { return nil }
                if tier1Only && (item.userInfo["tier"] as? String) == AlertTier.review.rawValue { return nil }
                return keepPanes.contains(key.pane) ? nil : item.identifier
            }
            return nil
        }
    }

    /// Returns identifiers of delivered notifications on `machine` matching any pane in `cleared` OR any Tier-1
    /// notification on `machine` not in `needsYouPanes` (when provided).
    static func clearIdentifiers(
        delivered: [(identifier: String, userInfo: [AnyHashable: Any])],
        machine: UUID,
        machineLabel: String? = nil,
        cleared: Set<UInt64>,
        needsYouPanes: Set<UInt64>? = nil
    ) -> [String] {
        let machineID = machine.uuidString
        var matched = Set<String>()
        for pane in cleared {
            matched.insert(AlertCoordinator.notificationIdentifier(machine: machineID, pane: pane))
            if let machineLabel {
                matched.insert(PushLabel.collapseID(label: machineLabel, pane: pane))
            }
        }
        for item in delivered {
            if let itemMachine = item.userInfo["machine"] as? String,
               let pane = (item.userInfo["pane"] as? NSNumber)?.uint64Value,
               itemMachine == machineID {
                if cleared.contains(pane) {
                    matched.insert(item.identifier)
                } else if let needsYouPanes {
                    let tier = item.userInfo["tier"] as? String
                    if tier != AlertTier.review.rawValue && !needsYouPanes.contains(pane) {
                        matched.insert(item.identifier)
                    }
                }
            } else if let key = AlertCoordinator.parseNotificationIdentifier(item.identifier),
                      key.machine == machineID,
                      cleared.contains(key.pane) {
                matched.insert(item.identifier)
            }
        }
        return Array(matched)
    }
}

/// How an agent alert shows: AgentNotice's subtitle and body under a title that says first whether the user
/// has to act, threaded by machine and workspace so one workspace's alerts stack. The same for a push
/// (ClothoNotify) and the app's foreground notification.
enum AlertText {
    /// Sets the title, subtitle and body. The title is ClothoKit's `AgentNotice.placeTitle`, the same as the
    /// Mac's: "Needs you · Platform › cargo test" when the user has to act, "Done · Platform › cargo test" for
    /// a turn that just finished, and without a tab "Needs you · Platform". A record without `needsUser` (an
    /// older daemon) or without a workspace keeps the notice's own title.
    static func apply(_ notice: AgentNotice, state: String, needsUser: Bool?, workspace: String?, tab: String?,
                      to content: UNMutableNotificationContent) {
        content.title = AgentNotice.placeTitle(state: state, needsUser: needsUser, workspace: workspace, tab: tab) ?? notice.title
        content.subtitle = notice.subtitle
        content.body = notice.body
        if state == "done", needsUser == false { content.sound = nil }
    }

    /// Machine and workspace (its id, else its name); the machine alone when the workspace isn't known.
    static func thread(machine: UUID, workspace: String?) -> String {
        guard let workspace, !workspace.isEmpty else { return machine.uuidString }
        return machine.uuidString + "/" + workspace
    }
}

/// What an agent alert lets the user do without opening the app:
/// - `agent.permission`: Allow, Deny, Deny with Reason…, Mute (all decisions require device unlock)
/// - `agent.plan`: Approve Plan, Request Changes…, Mute (all decisions require device unlock)
/// - `agent.question.choices.<slot>`: dynamic 1..3 single-select option buttons + Other… (all require unlock)
/// - `agent.question`: Reply…, Snooze 15m, Mute (Reply requires device unlock)
/// - `agent.review`: Resolve, Reply…, Mute (Reply requires device unlock)
/// Registered identically by the app and `ClothoNotify`, matching macOS (`AlertNotificationCategory`).
/// Uses a small bounded rotating pool (`dynamicChoicePoolSize`) so dynamic categories NEVER grow unbounded
/// and NEVER touch `UserDefaults` (keeping `ClothoNotify` 100% Data Not Collected).
enum AlertActions {
    static let permissionCategory = AlertNotificationCategory.permission.rawValue
    static let planCategory = AlertNotificationCategory.plan.rawValue
    static let questionCategory = AlertNotificationCategory.question.rawValue
    static let reviewCategory = AlertNotificationCategory.review.rawValue
    /// Legacy alias kept registered so pre-upgrade delivered notifications still show Reply.
    static let replyCategory = "agent.reply"
    /// Bounded rotating pool prefix for dynamic Lock Screen multiple-choice notifications.
    static let dynamicChoiceCategoryPrefix = "agent.question.choices."
    /// Maximum number of concurrent dynamic choice category slots (`0..<8`).
    static let dynamicChoicePoolSize = 8

    static let allow = "allow"
    static let deny = "deny"
    static let denyWithReason = "denyReason"
    static let approvePlan = "approvePlan"
    static let requestChanges = "requestChanges"
    static let choicePrefix = "choice."
    static let choiceOther = "choice.other"
    static let reply = "reply"
    static let resolve = "resolve"
    static let snooze15m = "snooze15m"
    static let mute = "mute"

    static func choiceIdentifier(index: Int) -> String {
        "\(choicePrefix)\(index)"
    }

    static func choiceIndex(from identifier: String) -> Int? {
        guard identifier.hasPrefix(choicePrefix) else { return nil }
        return Int(identifier.dropFirst(choicePrefix.count))
    }

    /// Deterministic bounded pool slot (`0..<dynamicChoicePoolSize`) for `requestID`, requiring zero
    /// persistent storage or `UserDefaults`.
    static func poolSlot(for requestID: String) -> Int {
        var hash: UInt64 = 14_695_981_039_346_656_037 // FNV-1a 64-bit offset basis
        for byte in requestID.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return Int(hash % UInt64(dynamicChoicePoolSize))
    }

    static func isValidDynamicPoolIdentifier(_ identifier: String) -> Bool {
        guard identifier.hasPrefix(dynamicChoiceCategoryPrefix),
              let slot = Int(identifier.dropFirst(dynamicChoiceCategoryPrefix.count)) else { return false }
        return (0..<dynamicChoicePoolSize).contains(slot)
    }

    /// Builds a dynamic Lock Screen category when `reqKind == .question`, `questions.count == 1`,
    /// `!q.multiSelect`, and `(1...3).contains(q.options.count)`. All choice buttons and `Other…`
    /// require device unlock (`.authenticationRequired`).
    static func dynamicQuestionCategory(requestID: String, questions: [AskQuestion]?) -> UNNotificationCategory? {
        guard !requestID.isEmpty,
              let questions, questions.count == 1,
              let question = questions.first,
              !question.multiSelect,
              (1...3).contains(question.options.count) else { return nil }
        var actions: [UNNotificationAction] = []
        for (idx, option) in question.options.enumerated() {
            let safe = DiffText.display(option.label).trimmingCharacters(in: .whitespacesAndNewlines)
            let clipped = safe.count > 48 ? String(safe.prefix(47)) + "…" : safe
            actions.append(UNNotificationAction(
                identifier: choiceIdentifier(index: idx),
                title: clipped.isEmpty ? "Option \(idx + 1)" : clipped,
                options: [.authenticationRequired]
            ))
        }
        actions.append(UNTextInputNotificationAction(
            identifier: choiceOther,
            title: "Other…",
            options: [.authenticationRequired],
            textInputButtonTitle: "Send",
            textInputPlaceholder: "Your answer…"
        ))
        let slot = poolSlot(for: requestID)
        return UNNotificationCategory(
            identifier: "\(dynamicChoiceCategoryPrefix)\(slot)",
            actions: actions,
            intentIdentifiers: [],
            options: []
        )
    }

    /// Convenience builder from a decrypted `PushAlertPayload`.
    static func dynamicQuestionCategory(for payload: PushAlertPayload) -> UNNotificationCategory? {
        guard payload.state == "waiting",
              payload.hasPermissionRequest,
              payload.effectiveReqKind == .question,
              let requestID = payload.requestID else { return nil }
        return dynamicQuestionCategory(requestID: requestID, questions: payload.questions)
    }

    /// Merges static `categories` with existing bounded dynamic pool categories and an optional new dynamic
    /// category, ensuring previously registered pool slots stay alive while never growing past `dynamicChoicePoolSize`.
    static func mergedCategories(
        existing: Set<UNNotificationCategory>,
        adding dynamic: UNNotificationCategory?
    ) -> Set<UNNotificationCategory> {
        var result = categories
        for category in existing where isValidDynamicPoolIdentifier(category.identifier) {
            if let dynamic, category.identifier == dynamic.identifier { continue }
            result.insert(category)
        }
        if let dynamic {
            result.insert(dynamic)
        }
        return result
    }

    /// Canonical category for a decrypted `PushAlertPayload`.
    static func category(for payload: PushAlertPayload) -> String {
        if payload.state == "waiting", payload.hasPermissionRequest {
            switch payload.effectiveReqKind {
            case .question:
                if let dyn = dynamicQuestionCategory(for: payload) {
                    return dyn.identifier
                }
                return questionCategory
            case .plan:
                return planCategory
            case .permission:
                return permissionCategory
            }
        }
        guard payload.canReply, payload.state == "waiting" || payload.state == "done" else { return "" }
        return payload.tier == .review ? reviewCategory : questionCategory
    }

    /// Canonical category for state, optional request ID/kind/questions, reply support, and alert tier.
    static func category(
        state: String,
        request: String?,
        acceptsReplies: Bool,
        tier: AlertTier? = nil,
        reqKind: PermissionRequestKind? = nil,
        questions: [AskQuestion]? = nil
    ) -> String {
        if state == "waiting", let request, !request.isEmpty {
            switch reqKind ?? ((questions?.isEmpty == false) ? .question : .permission) {
            case .question:
                if let dyn = dynamicQuestionCategory(requestID: request, questions: questions) {
                    return dyn.identifier
                }
                return questionCategory
            case .plan:
                return planCategory
            case .permission:
                return permissionCategory
            }
        }
        guard acceptsReplies, state == "waiting" || state == "done" else { return "" }
        let resolvedTier = tier ?? (state == "done" ? .review : .action)
        return resolvedTier == .review ? reviewCategory : questionCategory
    }

    static var categories: Set<UNNotificationCategory> {
        let allowAction = UNNotificationAction(identifier: allow, title: "Allow", options: [.authenticationRequired])
        let denyAction = UNNotificationAction(identifier: deny, title: "Deny", options: [.destructive, .authenticationRequired])
        let reasonAction = UNTextInputNotificationAction(identifier: denyWithReason, title: "Deny with Reason…",
                                                         options: [.destructive, .authenticationRequired], textInputButtonTitle: "Deny",
                                                         textInputPlaceholder: "Tell the agent why")
        let approvePlanAction = UNNotificationAction(identifier: approvePlan, title: "Approve Plan",
                                                     options: [.authenticationRequired])
        let requestChangesAction = UNTextInputNotificationAction(identifier: requestChanges, title: "Request Changes…",
                                                                 options: [.destructive, .authenticationRequired],
                                                                 textInputButtonTitle: "Send",
                                                                 textInputPlaceholder: "Describe requested changes…")
        let replyAction = UNTextInputNotificationAction(identifier: reply, title: "Reply…", options: [.authenticationRequired],
                                                        textInputButtonTitle: "Send", textInputPlaceholder: "Message")
        let resolveAction = UNNotificationAction(identifier: resolve, title: "Resolve", options: [])
        let snoozeAction = UNNotificationAction(identifier: snooze15m, title: "Snooze 15m", options: [])
        let muteAction = UNNotificationAction(identifier: mute, title: "Mute", options: [.destructive])
        return [
            UNNotificationCategory(identifier: permissionCategory, actions: [allowAction, denyAction, reasonAction, muteAction],
                                   intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: planCategory, actions: [approvePlanAction, requestChangesAction, muteAction],
                                   intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: questionCategory, actions: [replyAction, snoozeAction, muteAction],
                                   intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: reviewCategory, actions: [resolveAction, replyAction, muteAction],
                                   intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: replyCategory, actions: [replyAction],
                                   intentIdentifiers: [], options: []),
        ]
    }
}
