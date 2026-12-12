import Foundation

// N12-12: Teverun and Jager GT packets, checked against our own recordings of one scooter of each (display next to the log). Every packet
// carries a checksum; one that fails is never read. A value these scooters don't send stays nil, never 0.

/// Teverun: 20 bytes, `55 | id | data | CRC-8`, numbers high byte first.
public struct PacketTeverun: Equatable, Sendable {
    public let bytes: [UInt8]
    public static let modeId: UInt8 = 0x71, rideId: UInt8 = 0x72, totalsId: UInt8 = 0x73

    public var id: UInt8 { bytes[1] }

    // 71
    public var mode: Int? { (1...5).contains(bytes[3]) ? Int(bytes[3]) : nil }

    // 72
    public var brake: Bool { bytes[10] & 0x04 != 0 }
    public var parked: Bool { bytes[11] & 0x80 != 0 }
    public var motorPowered: Bool { bytes[11] & 0x08 != 0 }
    /// 🟡 scale not checked under load
    public var currentA: Double { Double(Decoder.be(bytes, 12, 2)) / 10 }
    /// Time of one wheel turn, ms-like; large = standing still
    public var wheelRaw: Int { Decoder.be(bytes, 15, 2) }
    public static let stillRaw = 3000
    /// km/h = turns × an 11-inch wheel. nil for 0 (never seen; it would be endless speed)
    public var speedKmh: Double? {
        if wheelRaw >= Self.stillRaw { return 0 }
        return wheelRaw > 0 ? 287.0 * 11 / Double(wheelRaw) : nil
    }
    /// 🟡 °C
    public var motorC: Double { Double(bytes[17]) }

    // 73
    /// Whole kilometres: good for the service book, too coarse for a ride's distance
    public var totalKm: Int { Decoder.be(bytes, 8, 3) }
    public var batteryPct: Int? { bytes[13] <= 100 ? Int(bytes[13]) : nil }
}

/// Jager GT: `1A A1 | type | 03 | length | data | CRC-16 (high byte first) | 1F F1`.
public struct PacketJager: Equatable, Sendable {
    public let bytes: [UInt8]
    public static let rideType: UInt8 = 0x20, powerType: UInt8 = 0x21, statusType: UInt8 = 0x22
    /// Whole packet length by type (the length byte of type 21 is wrong on the scooter, so it is not used)
    public static let lengths: [UInt8: Int] = [rideType: 27, powerType: 28, statusType: 10]
    /// 48 V pack, with room on both sides
    public static let voltageRange = 34.0...60.0

    public var type: UInt8 { bytes[2] }
    private func d(_ i: Int) -> UInt8 { bytes[5 + i] }

    // 20
    public var headlight: Bool { d(0) & 0x10 != 0 }
    public var brake: Bool { d(1) & 0x08 != 0 }
    public var batteryPct: Int? { d(3) <= 100 ? Int(d(3)) : nil }
    /// Whole km/h
    public var speedKmh: Double { Double(d(5)) }
    public var mode: Int { Int(d(10)) }

    // 21
    public var voltage: Double { Double(Decoder.le(bytes, 7, 2)) / 100 }
    /// 🟡 scale not checked under load
    public var currentA: Double { Double(Decoder.le(bytes, 9, 2)) / 100 }
}

extension Decoder {
    /// Big-endian unsigned integer
    static func be(_ b: [UInt8], _ start: Int, _ count: Int) -> Int {
        var value = 0
        for i in 0..<count { value = value << 8 | Int(b[start + i]) }
        return value
    }

    /// CRC-8, polynomial 07, start 0
    public static func crc8(_ b: ArraySlice<UInt8>) -> UInt8 {
        var c: UInt8 = 0
        for x in b {
            c ^= x
            for _ in 0..<8 { c = c & 0x80 != 0 ? (c << 1) ^ 0x07 : c << 1 }
        }
        return c
    }

    /// CRC-16/Modbus
    public static func crc16(_ b: ArraySlice<UInt8>) -> UInt16 {
        var c: UInt16 = 0xFFFF
        for x in b {
            c ^= UInt16(x)
            for _ in 0..<8 { c = c & 1 != 0 ? (c >> 1) ^ 0xA001 : c >> 1 }
        }
        return c
    }

    public static func isTeverun(_ b: [UInt8]) -> Bool {
        b.count == 20 && b[0] == 0x55 && crc8(b[0..<19]) == b[19]
    }

    public static func isJager(_ b: [UInt8]) -> Bool {
        guard b.count >= 10, b[0] == 0x1A, b[1] == 0xA1, b[b.count - 2] == 0x1F, b[b.count - 1] == 0xF1,
              PacketJager.lengths[b[2]] == b.count else { return false }
        let crc = UInt16(b[b.count - 4]) << 8 | UInt16(b[b.count - 3])
        return crc16(b[2..<(b.count - 4)]) == crc
    }
}

/// The newest Teverun / Jager GT packets of this connection. Nothing is shown before `goodToTrust` packets passed the checksum.
struct BetaState {
    static let goodToTrust = 3
    private(set) var good = 0
    private var ride: (t: Double, p: PacketTeverun)?
    private var mode: PacketTeverun?
    private var totals: PacketTeverun?
    private var jRide: (t: Double, p: PacketJager)?
    private var jPower: (t: Double, p: PacketJager)?

    var trusted: Bool { good >= Self.goodToTrust }

    /// Which fields came with this packet; nil for a packet with nothing to show
    mutating func take(_ p: PacketTeverun, at t: Double) -> FrameAssembler.Kind? {
        good += 1
        switch p.id {
        case PacketTeverun.rideId: ride = (t, p); return .full
        case PacketTeverun.modeId: mode = p; return .b
        case PacketTeverun.totalsId: totals = p; return .b
        default: return nil
        }
    }

    mutating func take(_ p: PacketJager, at t: Double) -> FrameAssembler.Kind? {
        good += 1
        switch p.type {
        case PacketJager.rideType: jRide = (t, p); return .a
        case PacketJager.powerType: jPower = (t, p); return .b
        default: return nil
        }
    }

    func frame(at t: Double) -> ScooterFrame? {
        if ride != nil || mode != nil || totals != nil {
            var f = ScooterFrame(t: t)
            f.layout = .teverun
            f.gear = mode?.mode
            f.batteryPct = totals?.batteryPct
            f.totalKm = totals?.totalKm
            if let r = ride {
                f.speedKmh = r.p.speedKmh
                f.brake = r.p.brake
                f.motorPowered = r.p.motorPowered
                f.ageA = t - r.t
                f.ageB = t - r.t
                if t - r.t <= f.layout.freshS {
                    f.currentA = r.p.currentA
                    f.temperatureC = r.p.motorC
                }
            }
            return f
        }
        guard jRide != nil || jPower != nil else { return nil }
        var f = ScooterFrame(t: t)
        f.layout = .jager
        if let r = jRide {
            f.speedKmh = r.p.speedKmh
            f.batteryPct = r.p.batteryPct
            f.gear = r.p.mode
            f.brake = r.p.brake
            f.headlight = r.p.headlight
            f.ageA = t - r.t
        }
        if let p = jPower {
            f.voltage = p.p.voltage
            f.ageB = t - p.t
            if t - p.t <= f.layout.freshS { f.currentA = p.p.currentA }
        }
        return f
    }
}
