import Foundation

/// Unified elapsed-time and duration formatting shared by the Mac and iOS apps.
public enum RelativeTime {
    /// Compact elapsed time since a Unix timestamp: `"now"`, `"12s"`, `"4m"`, `"2h"`, `"3d"`.
    public static func compact(since timestamp: Double, now: Date = Date()) -> String {
        compact(interval: max(0, now.timeIntervalSince1970 - timestamp))
    }

    /// Compact elapsed time since `date`: `"now"`, `"12s"`, `"4m"`, `"2h"`, `"3d"`.
    public static func compact(since date: Date, now: Date = Date()) -> String {
        compact(interval: max(0, now.timeIntervalSince(date)))
    }

    /// Compact elapsed time for an interval in seconds: `"now"` (< 5 s), `"12s"`, `"4m"`, `"2h"`, `"3d"`.
    public static func compact(interval: TimeInterval) -> String {
        let s = max(0, Int(interval.rounded(.down)))
        switch s {
        case ..<5: return "now"
        case ..<60: return "\(s)s"
        case ..<3600: return "\(s / 60)m"
        case ..<86400: return "\(s / 3600)h"
        default: return "\(s / 86400)d"
        }
    }

    /// Elapsed time with `"ago"`: `"just now"`, `"12s ago"`, `"4m ago"`, `"2h ago"`, `"3d ago"`.
    public static func ago(since timestamp: Double, now: Date = Date()) -> String {
        ago(interval: max(0, now.timeIntervalSince1970 - timestamp))
    }

    /// Elapsed time since `date` with `"ago"`.
    public static func ago(since date: Date, now: Date = Date()) -> String {
        ago(interval: max(0, now.timeIntervalSince(date)))
    }

    /// Elapsed interval with `"ago"`: `"just now"` (< 5 s), `"12s ago"`, `"4m ago"`, `"2h ago"`, `"3d ago"`.
    public static func ago(interval: TimeInterval) -> String {
        let short = compact(interval: interval)
        return short == "now" ? "just now" : "\(short) ago"
    }

    /// Short turn duration (`"12s"`, `"4m"`, `"1h 5m"`), or nil under 1 second.
    public static func duration(_ seconds: TimeInterval) -> String? {
        AgentNotice.duration(seconds)
    }

    /// Spoken wait/elapsed time for VoiceOver: `"less than a minute"`, `"1 minute"`, `"4 minutes"`, `"2 hours"`.
    public static func spoken(since timestamp: Double, now: Date = Date()) -> String {
        spoken(interval: max(0, now.timeIntervalSince1970 - timestamp))
    }

    /// Spoken elapsed interval for VoiceOver.
    public static func spoken(interval: TimeInterval) -> String {
        let s = max(0, Int(interval.rounded(.down)))
        switch s {
        case ..<60: return "less than a minute"
        case ..<3600:
            let m = s / 60
            return m == 1 ? "1 minute" : "\(m) minutes"
        case ..<86400:
            let h = s / 3600
            return h == 1 ? "1 hour" : "\(h) hours"
        default:
            let d = s / 86400
            return d == 1 ? "1 day" : "\(d) days"
        }
    }
}
