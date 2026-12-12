import XCTest
@testable import CorckieCore

/// N12-12: Teverun and Jager GT. Every byte here is made up (the real recordings stay off the repository).
final class Batch112ScootersTests: XCTestCase {

    // MARK: made-up packets

    private func teverun(_ id: UInt8, _ set: [Int: UInt8] = [:]) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: 20)
        b[0] = 0x55
        b[1] = id
        for (i, v) in set { b[i] = v }
        b[19] = Decoder.crc8(b[0..<19])
        return b
    }

    private func jager(_ type: UInt8, _ set: [Int: UInt8] = [:]) -> [UInt8] {
        let total = PacketJager.lengths[type] ?? 27
        var b: [UInt8] = [0x1A, 0xA1, type, 0x03, 0x12] + [UInt8](repeating: 0, count: total - 9)
        for (i, v) in set { b[5 + i] = v }
        let crc = Decoder.crc16(b[2..<b.count])
        return b + [UInt8(crc >> 8), UInt8(crc & 0xFF), 0x1F, 0xF1]
    }

    /// 25 km/h, brake on, motor on, 4.0 A, 31 °C
    private var tRide: [UInt8] { teverun(0x72, [10: 0x04, 11: 0x08, 13: 40, 15: 0, 16: 126, 17: 31]) }
    private var tMode: [UInt8] { teverun(0x71, [3: 2]) }
    private var tTotals: [UInt8] { teverun(0x73, [9: 0x01, 10: 0x2C, 13: 63]) }
    private var jRide: [UInt8] { jager(0x20, [0: 0x10, 1: 0x0A, 3: 71, 5: 18, 10: 3]) }
    private var jPower: [UInt8] { jager(0x21, [2: 0xC4, 3: 0x13, 4: 0xC8, 5: 0x00]) }   // 50.60 V, 2.00 A

    // MARK: checksums

    func test_checksums_knownValues() {
        XCTAssertEqual(Decoder.crc8(Array("123456789".utf8)[...]), 0xF4)        // the published check values
        XCTAssertEqual(Decoder.crc16(Array("123456789".utf8)[...]), 0x4B37)
    }

    // MARK: Teverun

    func test_teverun_fields() throws {
        guard case .teverun(let r) = Decoder.decode(tRide) else { return XCTFail("not a Teverun packet") }
        XCTAssertEqual(try XCTUnwrap(r.speedKmh), 25.06, accuracy: 0.01)
        XCTAssertTrue(r.brake)
        XCTAssertTrue(r.motorPowered)
        XCTAssertFalse(r.parked)
        XCTAssertEqual(r.currentA, 4.0, accuracy: 1e-9)
        XCTAssertEqual(r.motorC, 31)
        guard case .teverun(let m) = Decoder.decode(tMode) else { return XCTFail() }
        XCTAssertEqual(m.mode, 2)
        guard case .teverun(let s) = Decoder.decode(tTotals) else { return XCTFail() }
        XCTAssertEqual(s.totalKm, 300)
        XCTAssertEqual(s.batteryPct, 63)
    }

    func test_teverun_standingStill_isZero_notAlmostZero() {
        guard case .teverun(let r) = Decoder.decode(teverun(0x72, [15: 0x0B, 16: 0xB8])) else { return XCTFail() }
        XCTAssertEqual(r.speedKmh, 0)
        guard case .teverun(let none) = Decoder.decode(teverun(0x72)) else { return XCTFail() }
        XCTAssertNil(none.speedKmh, "a turn time of 0 is no speed, not an endless one")
    }

    func test_teverun_badChecksum_isNeverRead() {
        var b = tRide
        b[16] ^= 0x01
        XCTAssertEqual(Decoder.decode(b), .unknown(length: 20))
    }

    /// A Teverun packet whose checksum happens to be 0 also fits the loose G2 layout: the Teverun check comes first
    func test_teverun_checksumZero_isNotReadAsAG100() throws {
        var found = false
        for hi in UInt8(0)...255 where !found {
            let b = teverun(0x72, [5: 1, 15: hi, 16: 126])
            guard b[19] == 0 else { continue }
            found = true
            XCTAssertTrue(Decoder.isG2PacketA(b), "this is the trap")
            guard case .teverun = Decoder.decode(b) else { return XCTFail("read as a G100") }
        }
        XCTAssertTrue(found)
    }

    // MARK: Jager GT

    func test_jager_fields_andTheWrongLengthByte() {
        XCTAssertEqual(jRide.count, 27)
        XCTAssertEqual(jPower.count, 28)
        guard case .jager(let r) = Decoder.decode(jRide) else { return XCTFail("not a Jager packet") }
        XCTAssertEqual(r.speedKmh, 18)
        XCTAssertEqual(r.batteryPct, 71)
        XCTAssertEqual(r.mode, 3)
        XCTAssertTrue(r.brake)
        XCTAssertTrue(r.headlight)
        guard case .jager(let p) = Decoder.decode(jPower) else { return XCTFail("type 21 says 18 bytes but sends 19") }
        XCTAssertEqual(p.voltage, 50.6, accuracy: 1e-9)
        XCTAssertEqual(p.currentA, 2.0, accuracy: 1e-9)
        var bad = jRide
        bad[10] ^= 0x10
        XCTAssertEqual(Decoder.decode(bad), .unknown(length: 27))
    }

    // MARK: recognition

    func test_nothingIsShownBeforeThreeGoodPackets() {
        var a = FrameAssembler()
        XCTAssertNil(a.ingest(tRide, at: 0))
        XCTAssertNil(a.ingest(tMode, at: 0.2))
        XCTAssertNotNil(a.ingest(tTotals, at: 0.4))
        a.reset()
        XCTAssertNil(a.ingest(tRide, at: 1), "a new connection is judged afresh")
    }

    func test_sameNameOtherData_isNotSupported() {
        var a = FrameAssembler()
        for i in 0..<4 { XCTAssertNil(a.ingest([0x1A, 0xA1, 0x20, 0x03, UInt8(i), 9, 9, 9, 0x1F, 0xF1], at: Double(i))) }
        XCTAssertTrue(a.numbersUnsupported)
    }

    func test_profiles_findAndListen_neverToAWriteChannel() {
        XCTAssertEqual(ScooterProfile.named("T1IL0000000"), .teverun)
        XCTAssertEqual(ScooterProfile.named("YULUN"), .jager)
        XCTAssertEqual(ScooterProfile.named("G500"), .rnd)
        XCTAssertNil(ScooterProfile.named("YULUN2"))
        XCTAssertNil(ScooterProfile.named(nil))
        XCTAssertTrue(ScooterGatt.isScooter(name: "T1IL0000000", manufacturerData: []))
        XCTAssertEqual(KnownScooters.modelName(advertisedName: "T1IL0000000", makerTagged: false), "Teverun (beta)")
        XCTAssertEqual(KnownScooters.modelName(advertisedName: "YULUN", makerTagged: true), "Jager GT (beta)")
        // told by the service when there is no name; the Jager GT offers FFF0 too
        XCTAssertEqual(ScooterProfile.offering(services: ["180A", "FFF0"]), .rnd)
        XCTAssertEqual(ScooterProfile.offering(services: ["FFF0", "FF60"]), .jager)
        XCTAssertNil(ScooterProfile.offering(services: ["180A"]))

        for p in ScooterProfile.all {
            for d in ScooterGatt.denied { XCTAssertFalse(ScooterGatt.maySubscribe(d, on: p), "\(p.id) \(d)") }
            for n in p.notify { XCTAssertTrue(ScooterGatt.maySubscribe(n.lowercased(), on: p)) }
        }
        XCTAssertTrue(ScooterGatt.isDenied("49535343-8841-43f4-a8d4-ecbe34729bb3"))
        XCTAssertTrue(ScooterGatt.isDenied("FF62"))
        XCTAssertFalse(ScooterGatt.maySubscribe("FF61", on: .rnd), "each scooter: its own channels only")
        XCTAssertFalse(ScooterGatt.maySubscribe("FFF2", on: .jager))
    }

    // MARK: the RND scooters are untouched

    func test_rnd_sameLimitsAsBefore() {
        XCTAssertEqual(ScooterProfile.rnd.dataService, ScooterGatt.dataService)
        XCTAssertEqual(ScooterProfile.rnd.notify, [ScooterGatt.statusStream])
        XCTAssertEqual(ScooterGatt.knownNames["G2"], "RND G100")
        XCTAssertEqual(ScooterGatt.knownNames["G500"], "RND G500")
        for l in [ScooterLayout.g2, .g500] {
            XCTAssertEqual(l.freshS, 2.0)
            XCTAssertNil(l.sampleEveryS)
            XCTAssertFalse(l.beta)
            XCTAssertTrue(l.sendsHeadlight)
        }
    }

    // MARK: blank, never 0

    private func teverunRide(seconds: Int) -> ScooterPipeline {
        var pipe = ScooterPipeline()
        pipe.handle(TimedScooterEvent(t: 0, event: .connected))
        for i in 0..<seconds {
            let t = Double(i)
            pipe.handle(TimedScooterEvent(t: t, event: .packet(tRide)))
            if i % 3 == 0 { pipe.handle(TimedScooterEvent(t: t + 0.2, event: .packet(tTotals))) }
            pipe.handle(TimedScooterEvent(t: t + 0.4, event: .packet(tMode)))
        }
        return pipe
    }

    func test_teverun_whatItDoesNotSend_staysBlank() throws {
        let pipe = teverunRide(seconds: 40)
        let f = try XCTUnwrap(pipe.frame)
        XCTAssertNil(f.voltage)
        XCTAssertNil(f.powerW)
        XCTAssertNil(f.odometerKm, "whole km are too coarse for a ride's distance")
        XCTAssertEqual(f.totalKm, 300)
        XCTAssertEqual(f.shownTotalKm, 300)
        XCTAssertEqual(f.batteryPct, 63)
        XCTAssertEqual(f.gear, 2)
        XCTAssertEqual(pipe.plausibility.ignoredReadings, 0)
        XCTAssertFalse(pipe.plausibility.formatChanged)
        var s = RideSampler()
        let sample = try XCTUnwrap(s.offer(f, startT: 0))
        XCTAssertNil(sample.light, "not sent: not \"off\"")
        XCTAssertNil(sample.powerW)
    }

    func test_teverun_distanceComesFromTheWheel() {
        var samples: [RideSample] = []
        for i in 0...120 {
            samples.append(RideSample(t: Double(i) * 5, speedKmh: 24, batteryPct: 60))
        }
        let m = RideMetricsCalculator.compute(samples)
        XCTAssertEqual(m.distanceSource, "wheel")
        XCTAssertEqual(m.distanceM, 4_000, accuracy: 1)
        XCTAssertEqual(m.energyWhRaw, 0)
    }

    func test_oldValuesExpireByTheScootersOwnPace() throws {
        var a = FrameAssembler()
        for t in [0.0, 0.1, 0.2] { _ = a.ingest(tRide, at: t) }
        let slow = try XCTUnwrap(a.ingest(tMode, at: 3.5))
        XCTAssertNotNil(slow.currentA, "3.3 s between ride packets is normal here")
        let old = try XCTUnwrap(a.ingest(tMode, at: 6))
        XCTAssertNil(old.currentA)
        XCTAssertNil(old.temperatureC)
    }

    // MARK: the Jager GT's slow packets

    /// Packets of one type every 2.05 s: with a sample "every 5 s" a third of the steps passed 6 s and counted as a gap
    func test_jager_noFalseGapsBetweenSamples() throws {
        var pipe = ScooterPipeline()
        var sampler = RideSampler()
        var samples: [RideSample] = []
        pipe.handle(TimedScooterEvent(t: 0, event: .connected))
        for i in 0..<200 {
            let t = Double(i) * 2.05
            for (dt, p) in [(0.0, jRide), (0.1, jPower)] {
                pipe.handle(TimedScooterEvent(t: t + dt, event: .packet(p)))
                if let f = pipe.frame, f.t == t + dt, let s = sampler.offer(f, startT: 0) { samples.append(s) }
            }
        }
        for (a, b) in zip(samples, samples.dropFirst()) { XCTAssertLessThanOrEqual(b.t - a.t, RideMetricsCalculator.defaultMaxStepS) }
        let m = RideMetricsCalculator.compute(samples)
        XCTAssertEqual(m.gapScooterS, 0)
        let hours = (samples.last!.t - samples.first!.t) / 3600
        XCTAssertEqual(m.distanceM / 1000, 18 * hours, accuracy: 0.01)
        XCTAssertEqual(m.energyWhRaw, 50.6 * 2 * hours, accuracy: 0.2)
        XCTAssertEqual(pipe.plausibility.ignoredReadings, 0)
        XCTAssertFalse(pipe.plausibility.formatChanged)
    }

    // MARK: no warnings from unchecked readings

    func test_beta_noHeatWarning_noFaults() {
        var engine = RideEngine()
        engine.handle(.connected, at: 0)
        var f = ScooterFrame(t: 1)
        f.layout = .teverun
        f.speedKmh = 20
        f.temperatureC = 120
        f.currentA = 30
        f.ageA = 0
        f.ageB = 0
        engine.handle(.frame(f), at: 1)
        XCTAssertNil(engine.temperatureC)
        XCTAssertEqual(engine.speedKmh, 20)

        var tracker = LiveFaultTracker()
        var frames: [ScooterFrame] = []
        for i in 0..<60 {
            f.t = Double(i) * 0.2
            f.brake = true
            f.shuttingDown = i == 30
            frames.append(f)
            XCTAssertTrue(tracker.frame(f).isEmpty)
        }
        var book = FaultBook(), heat = HeatBook()
        let before = book
        let report = AfterRideFaults.run(RideFaultInput(scooterId: "s", firmware: "1", frames: frames, day: 1), book: &book, heat: &heat)
        XCTAssertTrue(report.findings.isEmpty)
        XCTAssertTrue(report.beyond.isEmpty)
        XCTAssertEqual(book, before, "nothing is learned from them either")
    }

    // MARK: battery size

    func test_batterySize_isAsked_notGuessed() {
        XCTAssertTrue(ScooterModels.asksPackSize(model: "Teverun (beta)"))
        XCTAssertTrue(ScooterModels.asksPackSize(model: "Jager GT (beta)"))
        XCTAssertFalse(ScooterModels.asksPackSize(model: "RND G500"))
        XCTAssertFalse(ScooterModels.asksPackSize(model: nil))
        XCTAssertNil(ScooterModels.pack(model: "Teverun (beta)"))
        XCTAssertTrue(ScooterModels.packChoices(model: "Teverun (beta)").isEmpty, "never the G100's sizes")
        XCTAssertEqual(ScooterModels.packV(model: "Teverun (beta)"), 60)
        XCTAssertEqual(ScooterModels.packV(model: "Jager GT (beta)"), 48)
    }
}
