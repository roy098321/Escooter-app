import Foundation

/// N12-12: how each kind of scooter is found and listened to. One entry per Bluetooth protocol.
/// Listening only: `notify` is everything the app may subscribe to on that scooter; write channels are on `ScooterGatt.denied`
/// (or are subscribed to without ever being written: `ReadOnlyGuardTests` allows no write call anywhere in the app).
public struct ScooterProfile: Equatable, Sendable {
    public let id: String
    /// Advertised name -> model name
    public let names: [String: String]
    /// The start of the advertised name -> model name (the rest of the name is the unit's own number)
    public let namePrefixes: [String: String]
    public let dataService: String
    public let notify: [String]
    /// Decoded from the shop recordings, not yet checked on the road
    public let beta: Bool

    /// RND G100 / G500 (Beken BK-BLE-1.0): exactly what the app did before the table
    public static let rnd = ScooterProfile(id: "rnd", names: ["G2": "RND G100", "G500": "RND G500"], namePrefixes: [:],
                                           dataService: "FFF0", notify: ["FFF2"], beta: false)
    /// Teverun: a serial-port style service. The second channel is also the one its own app writes to; the app only listens.
    public static let teverun = ScooterProfile(id: "teverun", names: [:], namePrefixes: ["T1IL": teverunModel],
                                               dataService: "49535343-FE7D-4AE5-8FA9-9FAFD205E455",
                                               notify: ["49535343-1E4D-4BD9-BA61-23C647249616",
                                                        "49535343-ACA3-481C-91EC-D85E28A60318"], beta: true)
    public static let jager = ScooterProfile(id: "jager", names: ["YULUN": jagerModel], namePrefixes: [:],
                                             dataService: "FF60", notify: ["FF61"], beta: true)

    public static let teverunModel = "Teverun (beta)"
    public static let jagerModel = "Jager GT (beta)"

    public static let all: [ScooterProfile] = [rnd, teverun, jager]

    public func model(name: String) -> String? {
        if let m = names[name] { return m }
        return namePrefixes.first { name.hasPrefix($0.key) }?.value
    }

    public static func named(_ name: String?) -> ScooterProfile? {
        guard let name else { return nil }
        return all.first { $0.model(name: name) != nil }
    }

    public static func with(id: String?) -> ScooterProfile? { all.first { $0.id == id } }

    /// No usable name (iOS sometimes hands back a scooter without one): told by the service it offers. The Jager GT also
    /// offers FFF0, so the more specific services are looked for first.
    public static func offering(services: [String]) -> ScooterProfile? {
        let have = Set(services.map(ScooterGatt.normalized))
        return [teverun, jager, rnd].first { have.contains($0.dataService) }
    }

    public func maySubscribe(_ uuid: String) -> Bool {
        let u = ScooterGatt.normalized(uuid)
        return notify.contains(u) && !ScooterGatt.isDenied(u)
    }
}
