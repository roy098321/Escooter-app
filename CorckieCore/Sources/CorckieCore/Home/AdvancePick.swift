import Foundation

/// N13-4 (batch 13, owner 23 Dec): a destination picked before the ride (phone in the pocket, gear on, then head out). The pick is
/// saved, so it survives the app being closed in the pocket, and holds for a ride that starts within 15 min. After that it is dropped.
/// The time of a pick is only for these 15 min; nothing is learned from it.
public struct AdvancePick: Codable, Equatable, Sendable {
    public static let validMs: Int64 = 15 * 60_000
    /// A pick already in use by a ride when the app was restarted: how long the resumed ride may take to show up
    public static let resumeWaitMs: Int64 = 60_000

    /// A saved route's id, or "place:<id>"
    public var key: String
    /// M6-01: follow the fastest combination of the route
    public var combination: Bool
    public var pickedAtMs: Int64
    /// The ride it was picked for is really riding: no time limit any more, and gone with the ride
    public var inRide: Bool

    public init(key: String, combination: Bool = false, pickedAtMs: Int64, inRide: Bool = false) {
        self.key = key
        self.combination = combination
        self.pickedAtMs = pickedAtMs
        self.inRide = inRide
    }

    /// Still good for a ride that starts now? A pick from the future (the phone clock was set back) is not.
    public func holds(atMs now: Int64) -> Bool {
        if inRide { return true }
        let age = now - pickedAtMs
        return age > -60_000 && age < Self.validMs
    }

    /// Whole minutes left, rounded up (15 right after the pick, 1 in the last minute); nil once it is over or in use
    public func minutesLeft(atMs now: Int64) -> Int? {
        guard !inRide, holds(atMs: now) else { return nil }
        let left = min(Self.validMs, Self.validMs - (now - pickedAtMs))
        return max(1, Int((Double(left) / 60_000).rounded(.up)))
    }

    /// Home, under the chosen place
    public static func line(minutesLeft: Int) -> String { "Next ride \u{00B7} \(minutesLeft) min" }

    public var json: String? { (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } }
    public static func parse(_ text: String?) -> AdvancePick? {
        text.flatMap { try? JSONDecoder().decode(AdvancePick.self, from: Data($0.utf8)) }
    }
}

/// The life of a pick, fed about once a second and at launch. The app's `RouteFollowSelection` holds one and saves `pick`.
public struct AdvancePickTracker: Equatable, Sendable {
    public private(set) var pick: AdvancePick?
    /// A ride is being recorded now (also one that is not really riding yet)
    public private(set) var recording = false
    private var riding = false
    private var restoredAtMs: Int64?

    public init() {}

    /// At launch: what was saved. A pick that ran out is dropped; one in use waits for its ride to be resumed.
    public init(saved: AdvancePick?, nowMs: Int64) {
        guard let saved, saved.holds(atMs: nowMs) else { return }
        pick = saved
        if saved.inRide { restoredAtMs = nowMs }
    }

    public mutating func choose(key: String?, combination: Bool = false, nowMs: Int64) {
        restoredAtMs = nil
        pick = key.map { AdvancePick(key: $0, combination: combination, pickedAtMs: nowMs, inRide: riding) }
    }

    /// - rideOn: a ride is recording · riding: it is really being ridden (not the scooter being wheeled out)
    public mutating func tick(rideOn: Bool, riding: Bool, nowMs: Int64) {
        if rideOn {
            if !recording {
                recording = true
                restoredAtMs = nil
                if let p = pick, !p.holds(atMs: nowMs) { pick = nil }
            }
            if riding {
                self.riding = true
                pick?.inRide = true
            }
            return
        }
        if recording {
            recording = false
            self.riding = false
            if pick?.inRide == true { pick = nil }      // the ride is over; a dropped one (never really riding) keeps the pick
        }
        guard let p = pick else { return }
        if p.inRide {
            if nowMs - (restoredAtMs ?? 0) > AdvancePick.resumeWaitMs { pick = nil }
        } else if !p.holds(atMs: nowMs) {
            pick = nil
        }
    }
}
