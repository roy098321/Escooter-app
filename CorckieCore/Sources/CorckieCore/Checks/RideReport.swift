import Foundation

/// N13-1 (batch 13): the ride report ("Send a ride report", first row of Settings). A fixed part is always in it; the rest of the room
/// goes to the rides worth looking at, best first. Pure rules, tested on Linux; `LogExporter` applies them.

/// Why a ride is in the report. The raw value is its score.
public enum ReportReason: Int, CaseIterable, Sendable {
    case newest = 0
    case leftOut = 30
    case newScooter = 40
    case warning = 50
    case restart = 60
    case unusualEnd = 70
    case ownerReport = 90
    case focus = 100

    public var why: String {
        switch self {
        case .newest: return "recent ride"
        case .leftOut: return "left out, merged or trimmed ride"
        case .newScooter: return "first rides of a scooter"
        case .warning: return "a warning, a fault or odd readings"
        case .restart: return "the app restarted during the ride"
        case .unusualEnd: return "ended in an unusual way"
        case .ownerReport: return "near something the rider reported"
        case .focus: return "on this version's watch list"
        }
    }
}

/// What this version wants to see more of. Each build sets its own short list.
public struct ReportFocus: Equatable, Sendable {
    public var title: String
    /// A diary line during the ride that holds this text (nil = not by diary)
    public var diaryText: String?
    public var withoutGps: Bool

    public init(title: String, diaryText: String? = nil, withoutGps: Bool = false) {
        self.title = title
        self.diaryText = diaryText
        self.withoutGps = withoutGps
    }

    public static let current: [ReportFocus] = [
        ReportFocus(title: "rides without any GPS", withoutGps: true),
        ReportFocus(title: "rides resumed after a restart", diaryText: "Resumed the open ride"),
        ReportFocus(title: "phone sensors started again", diaryText: "Sensors were silent"),
        ReportFocus(title: "destination picked in advance", diaryText: "Picked in advance")
    ]
}

public struct ReportRide: Equatable, Sendable {
    public var id: String
    public var startAt: Int64
    public var endAt: Int64?
    public var kind: String
    public var status: String
    public var endReason: String?
    public var scooterId: String?
    public var hasGps: Bool?
    public var ignoredReadings: Int
    public var merged: Bool

    public init(id: String, startAt: Int64, endAt: Int64?, kind: String, status: String, endReason: String?, scooterId: String?,
                hasGps: Bool?, ignoredReadings: Int, merged: Bool) {
        self.id = id
        self.startAt = startAt
        self.endAt = endAt
        self.kind = kind
        self.status = status
        self.endReason = endReason
        self.scooterId = scooterId
        self.hasGps = hasGps
        self.ignoredReadings = ignoredReadings
        self.merged = merged
    }
}

public enum RideReport {
    /// 20 MB asked, minus the 10 % safety margin
    public static let capBytes = 18 * 1_024 * 1_024
    /// The newest rides that are always in, in full
    public static let alwaysFullRides = 3
    /// Diary days always in full; older ones become one line each, unless something happened that day
    public static let fullDiaryDays = 7
    public static let firstRidesOfAScooter = 3
    /// Always under the button; never removed
    public static let disclaimer = "Includes your recent rides and places."
    /// From this score on a ride's whole diary day stays in full
    public static let keepDayFrom = ReportReason.restart.rawValue
    static let aroundReportMs: Int64 = 30 * 60_000
    static let beforeRideMs: Int64 = 2 * 60_000

    /// The diary lines the picker needs (the diary is big; the rest is not read into memory)
    public static func matters(_ line: DiaryLine) -> Bool {
        switch line.kind {
        case "app": return line.text.hasPrefix("Launch")
        case "ride", "report": return true
        case "voice", "log", "notification":
            return isWarning(line) || ReportFocus.current.contains { f in f.diaryText.map { line.text.contains($0) } ?? false }
        default: return false
        }
    }

    static func isWarning(_ line: DiaryLine) -> Bool {
        let t = line.text.lowercased()
        return line.kind == "voice" ? (t.contains("hot") || t.contains("fault") || t.contains("power")) : t.contains("fault:")
    }

    /// Every ride's reasons, strongest first. `newest` is always there, so no list is empty.
    public static func reasons(_ rides: [ReportRide], diary: [DiaryLine], ownerReports: [ClosedRange<Int64>],
                               focus: [ReportFocus] = ReportFocus.current) -> [String: [ReportReason]] {
        var firstOf: [String: Int] = [:]
        var out: [String: [ReportReason]] = [:]
        for r in rides.sorted(by: { $0.startAt < $1.startAt }) {
            let end = max(r.endAt ?? r.startAt, r.startAt)
            let span = (r.startAt - beforeRideMs)...(end + beforeRideMs)
            let lines = diary.filter { span.contains($0.atMs) }
            var why: Set<ReportReason> = [.newest]
            let noGps = r.hasGps == false && r.kind != "discarded"
            if focus.contains(where: { f in
                (f.withoutGps && noGps) || (f.diaryText.map { t in lines.contains { $0.text.contains(t) } } ?? false)
            }) { why.insert(.focus) }
            let near = (r.startAt - aroundReportMs)...(end + aroundReportMs)
            if ownerReports.contains(where: { $0.overlaps(near) }) { why.insert(.ownerReport) }
            if r.status == "recovered" || ["disconnected", "standstill", "recovered"].contains(r.endReason ?? "") { why.insert(.unusualEnd) }
            if lines.contains(where: { ($0.kind == "app" && $0.text.hasPrefix("Launch") && $0.atMs >= r.startAt && $0.atMs <= end)
                || $0.text.contains("Resumed the open ride") || $0.text.contains("Recovered ride") }) { why.insert(.restart) }
            if r.ignoredReadings >= 3 || lines.contains(where: isWarning) { why.insert(.warning) }
            if let s = r.scooterId {
                firstOf[s, default: 0] += 1
                if firstOf[s]! <= firstRidesOfAScooter { why.insert(.newScooter) }
            }
            if r.kind == "discarded" || r.merged { why.insert(.leftOut) }
            out[r.id] = why.sorted { $0.rawValue > $1.rawValue }
        }
        return out
    }

    /// The rides that are always in, in full
    public static func alwaysIn(_ rides: [ReportRide]) -> Set<String> {
        Set(rides.filter { $0.kind != "discarded" }.sorted { $0.startAt > $1.startAt }.prefix(alwaysFullRides).map(\.id))
    }

    /// One line for a diary day that is not in full: "2026-12-01: 812 lines (app 12, ride 40, ...)"
    public static func daySummary(day: String, kinds: [String: Int]) -> String {
        let parts = kinds.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        return "\(day): \(kinds.values.reduce(0, +)) lines" + (parts.isEmpty ? "" : " (\(parts))")
    }
}

/// manifest.json: what is in the report, why, and what was left out
public struct ReportManifest: Codable, Equatable, Sendable {
    public struct Ride: Codable, Equatable, Sendable {
        public var id: String
        public var startAt: Int64
        public var why: [String]
        public var inFull: Bool

        public init(id: String, startAt: Int64, why: [String], inFull: Bool) {
            self.id = id
            self.startAt = startAt
            self.why = why
            self.inFull = inFull
        }
    }

    public var format = 1
    public var version: String
    public var createdAtMs: Int64
    public var level: String
    public var scooterModel: String?
    public var capBytes = RideReport.capBytes
    public var watchList: [String]
    public var thresholds: [String: Double]
    public var rides: [Ride]
    public var leftOut: [String]

    public init(version: String, createdAtMs: Int64, level: String, scooterModel: String?, watchList: [String], thresholds: [String: Double],
                rides: [Ride], leftOut: [String]) {
        self.version = version
        self.createdAtMs = createdAtMs
        self.level = level
        self.scooterModel = scooterModel
        self.watchList = watchList
        self.thresholds = thresholds
        self.rides = rides
        self.leftOut = leftOut
    }
}
