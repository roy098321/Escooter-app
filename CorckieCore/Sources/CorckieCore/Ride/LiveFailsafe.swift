import Foundation

/// N13-6 (owner, 23 Dec): a number the app cannot know is not shown or said. The limits shared by the live screen and the voice.
public enum LiveFailsafe {
    /// No GPS fix for longer than this: the place is not known (a short tunnel stays under it)
    public static let gpsSilentMaxS = V09Director.gpsSilentMaxS
    /// The scooter link was away for longer than this: the battery level starts again from the live reading
    public static let relinkReseedS = 30.0
}

/// Wheel km against the place on the route, in 500 m pieces of wheel distance. When they drift 2 km apart the place is not trusted;
/// one piece that agrees again ends it. Off the route, without the scooter, or after a jump of the wheel distance it starts afresh.
public struct PlaceCheck: Equatable, Sendable {
    public static let pieceM = 500.0
    public static let agreeM = 150.0
    public static let maxDriftM = 2_000.0
    /// More wheel distance than this between two updates is a jump, not riding
    public static let jumpM = 200.0

    private var wheel0: Double?
    private var along0 = 0.0
    private var lastWheel: Double?
    private var driftM = 0.0

    public init() {}

    public var trusted: Bool { abs(driftM) < Self.maxDriftM }

    /// Nothing to compare now; what was found so far is kept until a piece agrees
    public mutating func pause() {
        wheel0 = nil
        lastWheel = nil
    }

    /// The rider left the route: a detour is not a drift
    public mutating func reset() { self = PlaceCheck() }

    public mutating func update(wheelM: Double, alongM: Double) {
        if let l = lastWheel, wheelM < l || wheelM - l > Self.jumpM { pause() }
        lastWheel = wheelM
        guard let w0 = wheel0 else {
            wheel0 = wheelM
            along0 = alongM
            return
        }
        guard wheelM - w0 >= Self.pieceM else { return }
        let d = (wheelM - w0) - (alongM - along0)
        driftM = abs(d) <= Self.agreeM ? 0 : driftM + d
        wheel0 = wheelM
        along0 = alongM
    }
}

/// "No GPS" said once per ride, after a minute without a fix that the app itself saw (not time from before a restart).
public struct NoGpsLine: Equatable, Sendable {
    public static let line = "No GPS. Map and arrival are off."
    private var since: Double?
    private var said = false

    public init() {}

    /// - gpsOffOnPurpose: the app switched GPS off to save the phone's battery (that has its own message)
    public mutating func update(gpsSilentS: Double, gpsOffOnPurpose: Bool, at t: Double) -> Bool {
        guard gpsSilentS > 0, !gpsOffOnPurpose else { since = nil; return false }
        if since == nil { since = t }
        guard !said, let s = since, t - s >= LiveFailsafe.gpsSilentMaxS else { return false }
        said = true
        return true
    }
}
