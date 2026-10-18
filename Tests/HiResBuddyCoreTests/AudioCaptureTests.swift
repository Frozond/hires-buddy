import XCTest
@testable import HiResBuddyCore

final class AudioCaptureTests: XCTestCase {
    func testFollowRateWithinAptXHDRates() {
        let aptx = CodecKind.aptxHD.supportedRates
        XCTAssertTrue(AudioCapture.followRate(deviceRate: 96_000, allowed: aptx) == (48_000, true))
        XCTAssertTrue(AudioCapture.followRate(deviceRate: 88_200, allowed: aptx) == (48_000, true))
        XCTAssertTrue(AudioCapture.followRate(deviceRate: 192_000, allowed: aptx) == (48_000, true))
        XCTAssertTrue(AudioCapture.followRate(deviceRate: 44_100, allowed: aptx) == (44_100, false))
        XCTAssertTrue(AudioCapture.followRate(deviceRate: 48_000, allowed: aptx) == (48_000, false))
        XCTAssertTrue(AudioCapture.followRate(deviceRate: 96_000, allowed: CodecKind.ldac.supportedRates) == (96_000, false))
    }

    func testRateOverriddenByTheCodecLimitIsPutBackWhenLifted() {
        let override = (original: 96_000.0, forced: 48_000.0)
        let ldac = CodecKind.ldac.supportedRates, aptx = CodecKind.aptxHD.supportedRates
        XCTAssertEqual(AudioCapture.rateToRestore(override, allowed: ldac, deviceRate: 48_000), 96_000)
        XCTAssertNil(AudioCapture.rateToRestore(override, allowed: aptx, deviceRate: 48_000), "still limited")
        XCTAssertNil(AudioCapture.rateToRestore(override, allowed: ldac, deviceRate: 44_100), "the player moved on")
        XCTAssertNil(AudioCapture.rateToRestore(nil, allowed: ldac, deviceRate: 48_000))
    }

    func testCaptureDeliversSilenceWhenNothingPlays() throws {
        try XCTSkipIf(OutputDeviceSwitcher().deviceID(named: AudioCapture.deviceName) == nil,
                      "\(AudioCapture.deviceName) driver not installed")
        let capture = try AudioCapture(sampleRate: 48000)
        let lock = NSLock()
        var blocks = 0
        var samples = 0
        var nonZero = 0
        let firstBlock = expectation(description: "first block")
        capture.start { block in
            lock.lock()
            blocks += 1
            samples += block.count
            nonZero += block.reduce(0) { $1 == 0 ? $0 : $0 + 1 }
            let isFirst = blocks == 1
            lock.unlock()
            if isFirst { firstBlock.fulfill() }
        }
        wait(for: [firstBlock], timeout: 0.5)
        capture.stop()
        lock.lock()
        defer { lock.unlock() }
        XCTAssertGreaterThan(samples, 0)
        XCTAssertEqual(samples % 2, 0, "interleaved stereo")
        XCTAssertEqual(nonZero, 0)
    }

    func testStreamableRatesAreFollowedAsTheyAre() {
        for hz in [44_100, 48_000, 88_200, 96_000] {
            XCTAssertTrue(AudioCapture.followRate(deviceRate: Float64(hz)) == (hz, false), "\(hz)")
        }
    }

    func testOtherRatesAreSetTo48k() {
        XCTAssertTrue(AudioCapture.followRate(deviceRate: 32_000) == (48_000, true))
        XCTAssertTrue(AudioCapture.followRate(deviceRate: 22_050) == (48_000, true))
        XCTAssertTrue(AudioCapture.followRate(deviceRate: 48_000.5) == (48_000, true))
    }

    func testThrowsWhenDeviceMissing() {
        XCTAssertThrowsError(try AudioCapture(deviceName: "no-such-device-xyz", sampleRate: 48000)) { error in
            XCTAssertEqual(error as? HBError, .deviceNotInstalled)
        }
    }
}
