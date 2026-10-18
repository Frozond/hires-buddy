import AptXEncoder
import Foundation
import LDACEncoder
import XCTest
@testable import HiResBuddyCore

final class AudioCodecTests: XCTestCase {
    func testEncodersConformWithTheirKindAndMediaHeader() throws {
        let ldac: any AudioCodec = try LDACEncoder(sampleRate: .hz48000, quality: .hq)
        XCTAssertEqual(ldac.kind, .ldac)
        XCTAssertEqual(ldac.samplesPerFrame, 128)
        XCTAssertEqual(ldac.nominalBitrateKbps, 990)

        let aptx: any AudioCodec = try AptXHDEncoder(sampleRate: .hz48000)
        XCTAssertEqual(aptx.kind, .aptxHD)
        XCTAssertEqual(aptx.samplesPerFrame, 4)
        XCTAssertEqual(aptx.nominalBitrateKbps, 576)

        let block = [Float](repeating: 0.1, count: 256)
        var ldacPacket: EncodedPacket?, aptxPacket: EncodedPacket?
        for _ in 0..<40 where ldacPacket == nil { ldacPacket = try block.withUnsafeBufferPointer { try ldac.encode($0) } }
        for _ in 0..<4 where aptxPacket == nil { aptxPacket = try block.withUnsafeBufferPointer { try aptx.encode($0) } }
        XCTAssertEqual(ldacPacket?.hasMediaHeader, true)
        XCTAssertEqual(aptxPacket?.hasMediaHeader, false)
    }

    func testCapabilitiesFromSessionDictionary() {
        let caps = CodecCapabilities(discovered: ["ldacRates": 0x3c, "aptxHDRates": 0x30, "aptxHDChannels": 0x02])
        XCTAssertEqual(caps, CodecCapabilities(ldacRates: 0x3c, aptxHDRates: 0x30, aptxHDChannels: 0x02))
        XCTAssertEqual(caps.available, [.ldac, .aptxHD])
        XCTAssertEqual(CodecCapabilities(discovered: [:]).available, [])
        XCTAssertEqual(CodecCapabilities(aptxHDRates: 0x30, aptxHDChannels: 0x01).available, [], "mono only")
        let data = try? JSONEncoder().encode(caps)
        XCTAssertEqual(data.flatMap { try? JSONDecoder().decode(CodecCapabilities.self, from: $0) }, caps)
    }
}
