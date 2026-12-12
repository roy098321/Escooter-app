import Foundation

/// N12-10 (owner 29 Nov): the ride's "Road" row. The weather knows rain, not a road that is still wet after it, so the rider can
/// turn it over with one press. Dry by default; Wet when the weather recorded rain; the rider's own choice wins (`ride.wetOverride`).
public struct RoadState: Equatable, Sendable {
    public var isWet: Bool
    public var changedByRider: Bool

    /// - override: `ride.wetOverride` ("wet" / "dry" / nil)
    /// - weather: `ride.wet` ("dry" / "light" / "heavy", nil = the weather is not known)
    public init(override: String?, weather: String?) {
        isWet = EnergyHint.isWet(override: override, weather: weather)
        changedByRider = override != nil
    }

    public var title: String { isWet ? "Wet" : "Dry" }
    public var line: String { changedByRider ? "Changed by you" : (isWet ? "Rain recorded" : "No rain recorded") }
}
