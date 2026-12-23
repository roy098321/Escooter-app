import Foundation

/// N13-3 (batch 13, B119): a ride must never record without the phone's sensors by accident. A ride is on, location is allowed and the
/// phone's battery is fine, but neither a GPS fix nor a barometer reading came for 20 s: the sensors are started again. (In a tunnel
/// the barometer still answers.) At most one try a minute.
public struct SensorWatch: Equatable, Sendable {
    public static let silenceS = 20.0
    public static let retryS = 60.0

    private var rideSince: Double?
    private var lastTry: Double?

    public init() {}

    /// - allowed: location permission is there and the phone battery policy has not turned the GPS off
    public mutating func shouldRestart(rideOn: Bool, allowed: Bool, lastDataAt: Double?, now: Double) -> Bool {
        guard rideOn, allowed else {
            rideSince = nil
            lastTry = nil
            return false
        }
        let since = rideSince ?? now
        rideSince = since
        guard now - max(since, lastDataAt ?? since) >= Self.silenceS else { return false }
        if let t = lastTry, now - t < Self.retryS { return false }
        lastTry = now
        return true
    }
}
