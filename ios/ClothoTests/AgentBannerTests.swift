import ClothoKit
import XCTest
@testable import Clotho

/// The local banner on an attention rise (AgentNotifier.banner), from agents decoded as the daemon sends them.
@MainActor
final class AgentBannerTests: XCTestCase {
    private let machine = Machine(name: "devbox", host: "devbox", user: "user")

    private func agent(_ json: String) throws -> AgentInfo {
        try JSONDecoder().decode(AgentInfo.self, from: Data(json.utf8))
    }

    private func banner(_ before: AgentInfo?, _ after: AgentInfo?) -> UNNotificationRequest? {
        AgentNotifier.banner(machine: machine, pane: 7, place: .init(workspace: "Platform", workspaceID: 3, tab: "cargo test"),
                             before: before, after: after)
    }

    func testQuietDoneRiseShowsNoBanner() throws {
        let running = try agent(#"{"kind":"claude","state":"running","source":"hook","attention":false}"#)
        let quietDone = try agent(#"{"kind":"claude","state":"done","source":"hook","attention":true,"quiet":true}"#)
        XCTAssertNil(banner(running, quietDone), "the user was at the pane: no banner, as the daemon sends no push")
        XCTAssertTrue(quietDone.needsAttention, "it still badges and shows in the Agents list")
    }

    func testLoudRisesShowABanner() throws {
        let running = try agent(#"{"kind":"claude","state":"running","source":"hook","attention":false}"#)
        // An older daemon sends no "quiet": that means not quiet.
        let olderDone = try agent(#"{"kind":"claude","state":"done","source":"hook","attention":true,"message":"All tests pass"}"#)
        let request = try XCTUnwrap(banner(running, olderDone))
        XCTAssertEqual(request.content.body, "All tests pass")
        XCTAssertEqual(request.content.userInfo["pane"] as? PaneID, 7)

        let loudDone = try agent(#"{"kind":"claude","state":"done","source":"hook","attention":true,"quiet":false}"#)
        XCTAssertNotNil(banner(running, loudDone))
        let waiting = try agent(#"{"kind":"claude","state":"waiting","source":"hook","attention":true,"quiet":false,"message":"Allow edit?"}"#)
        XCTAssertNotNil(banner(running, waiting))
        XCTAssertNotNil(banner(nil, waiting), "a pane first seen already waiting")
    }

    func testOnlyARiseShowsABanner() throws {
        let waiting = try agent(#"{"kind":"claude","state":"waiting","source":"hook","attention":true}"#)
        let stillWaiting = try agent(#"{"kind":"claude","state":"waiting","source":"hook","attention":true,"message":"Allow edit?"}"#)
        XCTAssertNil(banner(waiting, stillWaiting), "attention was already up")
        let muted = try agent(#"{"kind":"claude","state":"waiting","source":"hook","attention":true,"muted":true}"#)
        XCTAssertNil(banner(nil, muted))
        let detected = try agent(#"{"kind":"claude","state":"waiting"}"#)
        XCTAssertNil(banner(nil, detected), "a detected agent gone quiet doesn't need the user")
        XCTAssertNil(banner(waiting, nil), "the agent went away")
    }

    /// The title says what the banner wants, from the daemon's `needs_user`, and where (AlertText.title); the
    /// body stays AgentNotice's.
    func testTitleSaysNeedsYouOrDone() throws {
        let asking = try agent(#"{"kind":"claude","state":"waiting","source":"hook","attention":true,"needs_user":true,"message":"Which database?"}"#)
        XCTAssertEqual(banner(nil, asking)?.content.title, "Platform › cargo test")
        XCTAssertEqual(banner(nil, asking)?.content.body, "Which database?")
        let question = try agent(#"{"kind":"claude","state":"done","source":"hook","attention":true,"needs_user":true,"message":"Shall I push?"}"#)
        XCTAssertEqual(banner(nil, question)?.content.title, "Platform › cargo test")
        let failed = try agent(#"{"kind":"claude","state":"error","source":"hook","attention":true,"needs_user":true}"#)
        XCTAssertEqual(banner(nil, failed)?.content.title, "Platform › cargo test")
        let finished = try agent(#"{"kind":"claude","state":"done","source":"hook","attention":true,"needs_user":false,"message":"All tests pass"}"#)
        XCTAssertEqual(banner(nil, finished)?.content.title, "Done · Platform › cargo test")
        XCTAssertEqual(banner(nil, finished)?.content.body, "All tests pass")
        // An older daemon sends no needs_user: the title is AgentNotice's, as before.
        let older = try agent(#"{"kind":"claude","state":"done","source":"hook","attention":true,"message":"All tests pass"}"#)
        XCTAssertEqual(banner(nil, older)?.content.title,
                       AgentNotifier.notice(machine: machine, place: .init(workspace: "Platform", workspaceID: 3, tab: "cargo test"), agent: older).title)
        XCTAssertEqual(banner(nil, older)?.content.title, "Platform · Claude finished")
    }

    /// A turn that only finished is silent; anything the user has to act on, or from an older daemon, keeps its sound.
    func testOnlyAPlainDoneIsSilent() throws {
        let finished = try agent(#"{"kind":"claude","state":"done","source":"hook","attention":true,"needs_user":false}"#)
        let plain = try XCTUnwrap(banner(nil, finished), "a plain Done still shows a banner")
        XCTAssertNil(plain.content.sound)
        let question = try agent(#"{"kind":"claude","state":"done","source":"hook","attention":true,"needs_user":true}"#)
        XCTAssertNotNil(try XCTUnwrap(banner(nil, question)).content.sound, "done, but the user has to answer")
        let older = try agent(#"{"kind":"claude","state":"done","source":"hook","attention":true}"#)
        XCTAssertNotNil(try XCTUnwrap(banner(nil, older)).content.sound, "an older daemon: as before")
        let asking = try agent(#"{"kind":"claude","state":"waiting","source":"hook","attention":true,"needs_user":true}"#)
        XCTAssertNotNil(try XCTUnwrap(banner(nil, asking)).content.sound)
        let failed = try agent(#"{"kind":"claude","state":"error","source":"hook","attention":true,"needs_user":false}"#)
        XCTAssertNotNil(try XCTUnwrap(banner(nil, failed)).content.sound, "only done is ever silent")
    }

    /// An osc agent's text is a program's output: the banner shows it as typed, never read as Markdown.
    func testOscBannerIsPlainText() throws {
        let osc = try agent(#"{"kind":"other","state":"waiting","source":"osc","attention":true,"needs_user":true,"message":"**Build**  finished:\n see [log](http://x)","summary":"Build finished: see log"}"#)
        let request = try XCTUnwrap(banner(nil, osc))
        XCTAssertEqual(request.content.body, "**Build** finished: see [log](http://x)", "stars and link syntax as typed, on one line")
        XCTAssertEqual(request.content.categoryIdentifier, "", "a program's notification takes no reply")
        // By the source, not the kind: Antigravity's own osc notification shows as typed too.
        let antigravity = try agent(#"{"kind":"antigravity","state":"waiting","source":"osc","attention":true,"needs_user":true,"message":"**stars** stay"}"#)
        XCTAssertEqual(try XCTUnwrap(banner(nil, antigravity)).content.body, "**stars** stay")
        // The same text from a coding agent is Markdown, made plain as before.
        let claude = try agent(#"{"kind":"claude","state":"waiting","source":"hook","attention":true,"needs_user":true,"message":"**Build** finished: see [log](http://x)"}"#)
        XCTAssertEqual(try XCTUnwrap(banner(nil, claude)).content.body, "Build finished: see log")
    }

    /// A hook-reported agent whose text the daemon flags `plain_text` (clothod 0.1.39: a hooked Antigravity's
    /// wait carries its terminal's text): the banner shows it as typed. Who can reply stays on the source.
    func testFlaggedPlainTextBannerIsAsTyped() throws {
        let flagged = try agent(#"{"kind":"antigravity","state":"waiting","source":"hook","attention":true,"needs_user":true,"plain_text":true,"message":"Approve **Bash**:  touch `x_y` *now*","summary":"Approve Bash: touch x_y now"}"#)
        XCTAssertTrue(flagged.drawsPlainText)
        XCTAssertFalse(flagged.isOscSourced)
        let request = try XCTUnwrap(banner(nil, flagged))
        XCTAssertEqual(request.content.body, "Approve **Bash**: touch `x_y` *now*", "stars and backticks as typed, on one line")
        XCTAssertEqual(request.content.categoryIdentifier, AlertActions.questionCategory, "it still takes a reply through its hook")
        // The same agent without the flag is a coding agent's Markdown.
        let unflagged = try agent(#"{"kind":"antigravity","state":"waiting","source":"hook","attention":true,"needs_user":true,"message":"Approve **Bash**: touch it *now*"}"#)
        let plain = try XCTUnwrap(banner(nil, unflagged)).content.body
        XCTAssertFalse(plain.contains("*"), plain)
        XCTAssertTrue(plain.contains("Bash"), plain)
        // `plain_text: false` is the same as none.
        let off = try agent(#"{"kind":"antigravity","state":"waiting","source":"hook","attention":true,"needs_user":true,"plain_text":false,"message":"**stars** go"}"#)
        XCTAssertFalse(try XCTUnwrap(banner(nil, off)).content.body.contains("*"))
    }

    /// An idle agent (clothod 0.1.39's `idle`) is no news: no banner when it first shows, none when a wait ends
    /// in idle, none after a finished turn went idle, and none whatever else came with the flag.
    func testAnIdleAgentShowsNoBanner() throws {
        let idle = try agent(#"{"kind":"antigravity","state":"done","source":"hook","attention":false,"needs_user":false,"idle":true}"#)
        XCTAssertTrue(idle.isIdle)
        XCTAssertNil(banner(nil, idle), "a fresh agent at its prompt, before it ever waited")
        let running = try agent(#"{"kind":"antigravity","state":"running","source":"hook","attention":false}"#)
        XCTAssertNil(banner(running, idle))
        let waiting = try agent(#"{"kind":"antigravity","state":"waiting","source":"hook","attention":true,"needs_user":true,"plain_text":true,"message":"Approve?"}"#)
        XCTAssertNotNil(banner(idle, waiting), "the wait itself is news")
        XCTAssertNil(banner(waiting, idle), "the wait ended in idle")
        let done = try agent(#"{"kind":"antigravity","state":"done","source":"hook","attention":true,"needs_user":false,"message":"All set"}"#)
        XCTAssertNotNil(banner(running, done))
        XCTAssertNil(banner(done, idle), "done, then idle")
        // Defence: the daemon never sends `idle` with `attention`; if it did, idle wins.
        let odd = try agent(#"{"kind":"antigravity","state":"done","source":"hook","attention":true,"needs_user":true,"idle":true,"message":"x"}"#)
        XCTAssertNil(banner(nil, odd))
        XCTAssertNil(banner(running, odd))
        // An osc program's idle (OSC 7501 `state=idle`) too.
        let osc = try agent(#"{"kind":"mytool","state":"done","source":"osc","idle":true}"#)
        XCTAssertNil(banner(nil, osc))
    }

    /// An idle agent's notice (what a banner would say, were there one) says "is idle": never the place title's
    /// "Done · Workspace › Tab", though the agent's state is done and it has a Workspace and Tab.
    func testAnIdleAgentsNoticeSaysIdle() throws {
        let place = AgentNotifier.Place(workspace: "Platform", workspaceID: 3, tab: "cargo test")
        let idle = try agent(#"{"kind":"antigravity","state":"done","source":"hook","attention":false,"needs_user":false,"idle":true}"#)
        let title = AgentNotifier.notice(machine: machine, place: place, agent: idle).title
        XCTAssertTrue(title.contains("is idle"), title)
        XCTAssertFalse(title.hasPrefix("Done · "), title)
        XCTAssertFalse(title.contains("finished"), title)
        // The same agent after a finished turn takes the place title.
        let done = try agent(#"{"kind":"antigravity","state":"done","source":"hook","attention":true,"needs_user":false,"message":"All set"}"#)
        XCTAssertEqual(AgentNotifier.notice(machine: machine, place: place, agent: done).title, "Done · Platform › cargo test")
    }

    /// Reply is on the banner only for an agent that takes one (AgentInfo.acceptsReplies), as on its row.
    func testReplyCategoryOnlyForAnAgentThatTakesReplies() throws {
        func category(_ json: String) throws -> String {
            try XCTUnwrap(banner(nil, try agent(json))).content.categoryIdentifier
        }
        XCTAssertEqual(try category(#"{"kind":"claude","state":"waiting","source":"hook","attention":true,"message":"Which database?"}"#),
                       AlertActions.questionCategory)
        XCTAssertEqual(try category(#"{"kind":"gemini","state":"waiting","source":"hook","attention":true}"#), AlertActions.questionCategory)
        // Antigravity through its hook asks a question; it never has a request, so never the permission category.
        let antigravity = try category(#"{"kind":"antigravity","state":"waiting","source":"hook","attention":true}"#)
        XCTAssertEqual(antigravity, AlertActions.questionCategory)
        XCTAssertNotEqual(antigravity, AlertActions.permissionCategory)
        XCTAssertEqual(try category(#"{"kind":"antigravity","state":"waiting","source":"osc","attention":true}"#),
                       "", "its terminal's notification takes no reply")
        XCTAssertEqual(try category(#"{"kind":"claude","state":"done","source":"hook","attention":true,"needs_user":false}"#),
                       AlertActions.reviewCategory)
        XCTAssertEqual(try category(#"{"kind":"claude","state":"done","source":"hook","attention":true,"needs_user":true}"#),
                       AlertActions.questionCategory)
        XCTAssertEqual(try category(#"{"kind":"deploy","state":"waiting","source":"hook","attention":true,"message":"Approve the release?"}"#),
                       "", "a script's report")
        XCTAssertEqual(try category(#"{"kind":"deploy","state":"done","source":"hook","attention":true}"#), "")
        XCTAssertEqual(try category(#"{"kind":"other","state":"done","source":"osc","attention":true,"message":"done"}"#), "")
        XCTAssertEqual(try category(#"{"kind":"claude","state":"waiting","source":"detected","attention":true}"#),
                       "", "a detected agent (its bell): no Reply, as on its row")
    }

    /// A turn in the daemon's settle window hasn't asked for the user yet: no banner until attention rises.
    func testSettlingShowsNoBanner() throws {
        let running = try agent(#"{"kind":"claude","state":"running","source":"hook","attention":false}"#)
        let settling = try agent(#"{"kind":"claude","state":"done","source":"hook","attention":false,"settling":true}"#)
        XCTAssertNil(banner(running, settling))
        let odd = try agent(#"{"kind":"claude","state":"done","source":"hook","attention":true,"settling":true,"needs_user":true}"#)
        XCTAssertNil(banner(running, odd), "settling wins, whatever else came with it")
        // The window ends: attention rises, and that is the rise the banner is for.
        let settled = try agent(#"{"kind":"claude","state":"done","source":"hook","attention":true,"needs_user":false}"#)
        XCTAssertNotNil(banner(settling, settled))
    }
}
