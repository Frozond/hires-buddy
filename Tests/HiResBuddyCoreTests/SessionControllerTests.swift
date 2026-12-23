import BTStream
import CoreAudio
import Foundation
import XCTest
@testable import HiResBuddyCore
import LDACEncoder

@MainActor
final class SessionControllerTests: XCTestCase {
    func testConnectedHeadphonesAreSelectedByDefault() {
        let h = Harness(paired: [offline, xm4])
        h.controller.refreshHeadphones()
        XCTAssertEqual(h.controller.selected?.id, xm4.id)
        XCTAssertNil(h.defaults.string(forKey: "headphoneAddress"), "an automatic pick is not persisted")
    }

    func testSavedSelectionWinsOverConnected() {
        let h = Harness(paired: [offline, xm4])
        h.defaults.set(offline.id, forKey: "headphoneAddress")
        h.controller.refreshHeadphones()
        XCTAssertEqual(h.controller.selected?.id, offline.id)
        XCTAssertEqual(h.defaults.string(forKey: "headphoneAddress"), offline.id)
    }

    func testManualSelectionIsPersisted() {
        let h = Harness(paired: [offline, xm4])
        h.controller.refreshHeadphones()
        h.controller.selectHeadphones(offline)
        XCTAssertEqual(h.controller.selected?.id, offline.id)
        XCTAssertEqual(h.defaults.string(forKey: "headphoneAddress"), offline.id)
        h.controller.refreshHeadphones()
        XCTAssertEqual(h.controller.selected?.id, offline.id, "the manual choice survives a refresh")
    }

    func testStreamStatsCodecNameDefaultsToLDAC() {
        let h = Harness()
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        XCTAssertEqual(h.controller.streamer?.stats.codecName, "LDAC")
    }

    func testNoDeviceDisablesToggle() async {
        let h = Harness(paired: [])
        h.controller.refreshHeadphones()
        XCTAssertNil(h.controller.selected)
        XCTAssertFalse(h.controller.canEnable)
        h.controller.setEnabled(true)
        XCTAssertEqual(h.controller.phase, .off)
        XCTAssertTrue(h.recorder.sessions.isEmpty)
        XCTAssertEqual(h.directory.defaultOutput, xm4Output.id, "the output is left alone")
    }

    func testEnableSwitchesOutputAndStartsStream() async {
        let h = Harness()
        h.controller.refreshHeadphones()
        XCTAssertEqual(h.controller.selected?.id, xm4.id)
        XCTAssertTrue(h.controller.driverInstalled)
        XCTAssertTrue(h.controller.canEnable)

        h.controller.setEnabled(true)
        XCTAssertEqual(h.controller.phase, .connecting)
        XCTAssertEqual(h.directory.defaultOutput, hiresBuddy.id, "default output is HiRes Buddy")
        XCTAssertEqual(h.recorder.sessions.count, 1)
        XCTAssertEqual(h.recorder.sessions.first?.startedBit, LDACSampleRate.hz48000.avdtpBit)
        XCTAssertEqual(h.recorder.addresses, [xm4.id])

        h.recorder.sessions[0].move(to: .streaming)
        XCTAssertEqual(h.controller.phase, .streaming)
        XCTAssertTrue(h.capture.started, "capture starts once the session streams")
    }

    func testRejectedAddressFailsWithoutTouchingTheOutput() {
        let h = Harness()
        h.recorder.rejectsAddress = true
        var outputs: [AudioDeviceID] = []
        h.directory.startWatching(defaultOutputChanged: { [directory = h.directory] in outputs.append(directory.defaultOutput) },
                                  devicesChanged: {})
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        XCTAssertEqual(h.controller.phase, .error("Invalid address \(xm4.id)"))
        XCTAssertEqual(outputs, [], "the output was never switched, not even for a moment")
        XCTAssertNil(h.controller.streamer)
    }

    func testDisableRestoresOutputAndSystemAudio() async {
        let h = Harness()
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        h.recorder.sessions[0].move(to: .streaming)
        h.link.connected = [false, false, true]   // the restore hook drops the link, then macOS reconnects

        h.controller.setEnabled(false)
        XCTAssertTrue(h.recorder.sessions[0].stopCalled, "stopAndRestoreSystemAudio")
        XCTAssertTrue(h.capture.stopped)
        XCTAssertEqual(h.directory.defaultOutput, speakers.id, "output restored at once (headphones absent: fallback)")

        h.directory.devices.append(xm4Output)       // the headphones' output device is back
        await spin(until: { h.controller.phase == .off })
        XCTAssertEqual(h.controller.phase, .off)
        XCTAssertFalse(h.controller.isReturningHeadphones)
        XCTAssertEqual(h.directory.defaultOutput, xm4Output.id, "the previous output wins once it is back")
        XCTAssertNil(h.controller.stats)
    }

    func testSessionFailureGoesToErrorAndRestores() async {
        let h = Harness()
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        h.recorder.sessions[0].move(to: .streaming)

        h.recorder.sessions[0].move(to: .failed, error: HBSessionError(.errorSinkDisconnected))
        guard case .error(let message) = h.controller.phase else { return XCTFail("phase \(h.controller.phase)") }
        XCTAssertFalse(message.isEmpty)
        XCTAssertNotEqual(h.directory.defaultOutput, hiresBuddy.id, "output restored")
        XCTAssertTrue(h.controller.isReturningHeadphones)

        h.link.connected = [false, true]
        h.directory.devices.append(xm4Output)
        await spin(until: { !h.controller.isReturningHeadphones })
        XCTAssertFalse(h.controller.isReturningHeadphones)
        XCTAssertEqual(h.directory.defaultOutput, xm4Output.id)
        if case .error = h.controller.phase {} else { XCTFail("the error stays visible, phase \(h.controller.phase)") }
    }

    func testUnrequestedCloseShowsAnErrorAndRestores() async {
        let h = Harness()
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        h.recorder.sessions[0].move(to: .streaming)
        h.link.connected = [false, true]

        h.recorder.sessions[0].move(to: .closed)
        if case .error = h.controller.phase {} else { XCTFail("phase \(h.controller.phase)") }
        h.directory.devices.append(xm4Output)
        await spin(until: { !h.controller.isReturningHeadphones })
        XCTAssertEqual(h.directory.defaultOutput, xm4Output.id)
        h.controller.setEnabled(false)
        XCTAssertEqual(h.controller.phase, .off, "switching off clears the error")
    }

    func testRestoreThatThrowsIsRetried() async {
        let h = Harness()
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        h.recorder.sessions[0].move(to: .streaming)
        h.link.connected = [false, true]
        h.directory.devices.append(xm4Output)   // back already, but the HAL refuses the first switches
        h.directory.failingSets = 3

        h.controller.setEnabled(false)
        await spin(until: { h.controller.phase == .off })
        XCTAssertEqual(h.controller.phase, .off)
        XCTAssertEqual(h.directory.defaultOutput, xm4Output.id, "a throwing restore does not end the retries")
    }

    func testMicrophoneAnswerFromABackgroundQueueIsDeliveredOnMain() async {
        var answer: Bool?
        MicrophonePermission.request(
            status: .notDetermined,
            ask: { reply in DispatchQueue.global().async { reply(true) } },   // like TCC's reply thread
            completion: { granted in
                MainActor.assertIsolated()
                answer = granted
            })
        await spin(until: { answer != nil })
        XCTAssertEqual(answer, true)
    }

    func testQualityChangePropagatesWhileStreaming() async {
        let h = Harness()
        h.controller.refreshHeadphones()
        h.controller.quality = .hq
        h.controller.setEnabled(true)
        h.recorder.sessions[0].move(to: .streaming)
        XCTAssertEqual(h.controller.streamer?.quality, .hq)

        h.controller.quality = .mq
        XCTAssertEqual(h.controller.streamer?.quality, .mq)
        XCTAssertEqual(h.defaults.integer(forKey: "defaultQuality"), LDACQuality.mq.rawValue, "persisted")
        h.controller.setEnabled(false)
    }

    func testQualityModeDefaultsToAutoAndIsPersisted() {
        let h = Harness()
        XCTAssertEqual(h.controller.qualityMode, .auto)
        h.controller.qualityMode = .manual(.mq)
        XCTAssertEqual(h.controller.quality, .mq)
        XCTAssertEqual(h.makeController().qualityMode, .manual(.mq), "survives a relaunch")
        XCTAssertEqual(h.makeController().quality, .mq)
        h.controller.qualityMode = .auto
        XCTAssertEqual(h.makeController().qualityMode, .auto)
    }

    func testManualQualityDisablesAuto() async {
        let h = Harness()
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        h.recorder.sessions[0].move(to: .streaming)
        XCTAssertEqual(h.controller.streamer?.qualityMode, .auto)
        XCTAssertEqual(h.controller.streamer?.isAutoQualityActive, true)

        h.controller.quality = .sq   // the user picks 660
        XCTAssertEqual(h.controller.qualityMode, .manual(.sq))
        XCTAssertEqual(h.controller.streamer?.qualityMode, .manual(.sq))
        XCTAssertEqual(h.controller.streamer?.isAutoQualityActive, false, "the link is no longer observed")

        h.controller.qualityMode = .auto
        XCTAssertEqual(h.controller.streamer?.isAutoQualityActive, true)
        h.controller.setEnabled(false)
    }

    func testQuitWaitsForTheHeadphonesBeforeTerminating() async {
        let h = Harness()
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        h.recorder.sessions[0].move(to: .streaming)
        h.link.connected = [false, true]
        var terminated = false

        h.controller.quit { terminated = true }
        XCTAssertFalse(terminated, "not before the headphones are back")
        XCTAssertTrue(h.recorder.sessions[0].stopCalled)
        h.directory.devices.append(xm4Output)
        await spin(until: { terminated })
        XCTAssertTrue(terminated)
        XCTAssertEqual(h.directory.defaultOutput, xm4Output.id)
    }

    // MARK: - Final-review fixes

    func testCaptureThatFailsToStartShowsAnErrorInsteadOfStreaming() async {
        let h = Harness()
        h.controller.refreshHeadphones()
        h.capture.startError = HBError.coreAudio(-50)
        h.link.connected = [false, true]
        h.controller.setEnabled(true)
        h.recorder.sessions[0].move(to: .streaming)
        guard case .error(let message) = h.controller.phase else { return XCTFail("phase \(h.controller.phase)") }
        XCTAssertTrue(message.hasPrefix("Couldn't capture sound: "), message)
        XCTAssertTrue(h.recorder.sessions[0].stopCalled, "the headphones go back to macOS")
        XCTAssertNotEqual(h.directory.defaultOutput, hiresBuddy.id)
        h.directory.devices.append(xm4Output)
        await spin(until: { !h.controller.isReturningHeadphones })
    }

    func testSampleRateLostMidStreamShowsAnError() async {
        let h = Harness()
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        h.recorder.sessions[0].move(to: .streaming)
        XCTAssertEqual(h.controller.phase, .streaming)
        h.link.connected = [false, true]
        h.capture.fail(HBError.sampleRateChanged(expected: 48000, actual: 96000))
        guard case .error(let message) = h.controller.phase else { return XCTFail("phase \(h.controller.phase)") }
        XCTAssertTrue(message.contains("sample rate changed"), message)
        XCTAssertTrue(h.recorder.sessions[0].stopCalled)
        h.directory.devices.append(xm4Output)
        await spin(until: { !h.controller.isReturningHeadphones })
    }

    func testSourceRateChangeReconfiguresTheStream() async {
        let h = Harness()
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        h.recorder.sessions[0].move(to: .streaming)
        h.capture.changeRate(to: 96_000)
        XCTAssertEqual(h.recorder.sessions[0].reconfiguredBits, [LDACSampleRate.hz96000.avdtpBit])
        XCTAssertEqual(h.controller.streamer?.sampleRate, .hz96000)
        XCTAssertEqual(h.controller.phase, .streaming, "no error, the stream goes on")
        XCTAssertFalse(h.recorder.sessions[0].stopCalled)
        h.controller.setEnabled(false)
        h.directory.devices.append(xm4Output)
        await spin(until: { !h.controller.isReturningHeadphones })
    }

    func testStreamStartsAtTheDeviceRate() async {
        let h = Harness()
        h.capture.sampleRate = 96_000                       // the player left the device at 96 kHz
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        XCTAssertEqual(h.recorder.sessions[0].startedBit, LDACSampleRate.hz96000.avdtpBit)
        XCTAssertEqual(h.controller.streamer?.sampleRate, .hz96000)
        h.recorder.sessions[0].move(to: .streaming)
        XCTAssertEqual(h.controller.phase, .streaming)
        h.controller.setEnabled(false)
        h.directory.devices.append(xm4Output)
        await spin(until: { !h.controller.isReturningHeadphones })
    }

    func testHeadphonesThatLeftEndTheWaitQuicklyWithoutPaging() async {
        var timing = Harness.fastTiming
        timing.headphonesLeftTimeout = 0.3
        timing.reconnectTimeout = 30
        let h = Harness(timing: timing)
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        h.recorder.sessions[0].move(to: .streaming)
        h.link.connected = [false]                     // the link is gone and stays gone

        let failedAt = Date()
        h.recorder.sessions[0].move(to: .failed, error: HBSessionError(.errorSinkDisconnected))
        XCTAssertEqual(h.controller.phase, .error("The headphones disconnected"))
        XCTAssertTrue(h.controller.headphonesLeft, "the panel shows the error, not 'Returning…'")
        XCTAssertFalse(h.recorder.sessions[0].stopCalled, "nothing drops or pages the link")
        XCTAssertEqual(h.directory.defaultOutput, speakers.id, "output restored at once")
        await spin(until: { !h.controller.isReturningHeadphones })
        XCTAssertFalse(h.controller.isReturningHeadphones)
        XCTAssertLessThan(Date().timeIntervalSince(failedAt), 2, "the short wait, not the 30 s one")
        XCTAssertEqual(h.controller.phase, .error("The headphones disconnected"))
        XCTAssertFalse(h.controller.headphonesLeft)
    }

    func testQuitAfterTheHeadphonesLeftIsImmediate() async {
        let h = Harness()                              // default 5 s short wait
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        h.recorder.sessions[0].move(to: .streaming)
        h.link.connected = [false]
        h.recorder.sessions[0].move(to: .failed, error: HBSessionError(.errorSinkDisconnected))
        XCTAssertTrue(h.controller.isReturningHeadphones)

        var terminated = false
        h.controller.quit { terminated = true }
        XCTAssertTrue(terminated, "no wait for headphones that left on their own")
        XCTAssertFalse(h.controller.isReturningHeadphones)
        XCTAssertFalse(h.recorder.sessions[0].stopCalled)
    }

    func testSecondQuitCutsTheWaitShort() async {
        let h = Harness()
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        h.recorder.sessions[0].move(to: .streaming)
        h.link.connected = [true]                      // never seen dropping: the wait would run its 80 s
        var terminated = 0
        h.controller.quit { terminated += 1 }
        XCTAssertEqual(terminated, 0)
        XCTAssertTrue(h.controller.isReturningHeadphones)
        h.controller.quit { terminated += 1 }
        XCTAssertEqual(terminated, 2, "both quit requests complete at once")
        XCTAssertFalse(h.controller.isReturningHeadphones)
        XCTAssertNotEqual(h.directory.defaultOutput, hiresBuddy.id)
    }

    // MARK: - No probing; LDAC support learned from sessions

    func testRefreshDoesNotOpenAnyChannel() async {
        var opened: [UInt16] = []
        let real = HeadphoneDiscovery.channelOpener
        HeadphoneDiscovery.channelOpener = { _, psm, done in opened.append(psm); done(nil, -1) }
        defer { HeadphoneDiscovery.channelOpener = real }
        let h = Harness()
        h.controller.refreshHeadphones()
        h.controller.refreshHeadphones()            // panel opened again, "Refresh List"
        await spin(until: { !opened.isEmpty }, timeout: 0.3)
        XCTAssertEqual(opened, [], "no L2CAP channel is opened to connected headphones on refresh")
        XCTAssertTrue(h.recorder.sessions.isEmpty)
        XCTAssertEqual(h.controller.headphones.map(\.id), [xm4.id])
        XCTAssertNil(h.controller.selected?.ldacSampleRates, "unknown until a session streams")
    }

    func testUnknownLDACDeviceCanBeEnabled() {
        let h = Harness()
        h.controller.refreshHeadphones()
        XCTAssertNil(h.controller.selected?.ldacSampleRates)
        XCTAssertTrue(h.controller.canEnable, "unknown LDAC support does not block the toggle")
        h.controller.setEnabled(true)
        XCTAssertEqual(h.controller.phase, .connecting)
        XCTAssertEqual(h.recorder.sessions.count, 1)
        h.controller.setEnabled(false)
    }

    func testLDACRatesAreCachedAfterStreaming() async {
        let h = Harness()
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        h.recorder.sessions[0].rates = 0x3C
        h.recorder.sessions[0].move(to: .streaming)
        XCTAssertEqual(h.defaults.object(forKey: "ldacRates.\(xm4.id)") as? Int, 0x3C)
        XCTAssertEqual(h.controller.selected?.ldacSampleRates, 0x3C)
        XCTAssertEqual(h.controller.headphones.first?.ldacSampleRates, 0x3C)

        h.link.connected = [false, true]
        h.controller.setEnabled(false)
        h.directory.devices.append(xm4Output)
        await spin(until: { h.controller.phase == .off })
        let relaunched = h.makeController()
        relaunched.refreshHeadphones()
        XCTAssertEqual(relaunched.headphones.first?.ldacSampleRates, 0x3C, "merged from the cache on refresh")
        XCTAssertTrue(relaunched.canEnable)
    }

    func testNoLDACDeviceIsCachedAsZeroButCanRetry() async {
        let h = Harness()
        h.controller.refreshHeadphones()
        XCTAssertTrue(h.controller.canEnable)
        h.controller.setEnabled(true)
        h.link.connected = [false, true]
        h.recorder.sessions[0].sinkCount = 3              // free sink endpoints answered, none with LDAC
        h.recorder.sessions[0].move(to: .failed, error: HBSessionError(.errorNoHiResCodec))
        XCTAssertEqual(h.controller.phase, .error("The headphones don't support Hi-Res codecs"))
        XCTAssertEqual(h.defaults.object(forKey: "ldacRates.\(xm4.id)") as? Int, 0)
        XCTAssertEqual(h.controller.selected?.ldacSampleRates, 0)
        h.directory.devices.append(xm4Output)
        await spin(until: { !h.controller.isReturningHeadphones })
        XCTAssertFalse(h.controller.isReturningHeadphones)

        h.controller.refreshHeadphones()
        XCTAssertEqual(h.controller.selected?.ldacSampleRates, 0, "stays known after a refresh (shown as a hint)")
        XCTAssertTrue(h.controller.canEnable, "a cached 0 never locks the device out")
        h.controller.setEnabled(true)
        XCTAssertEqual(h.recorder.sessions.count, 2, "the retry starts a new session")
        h.recorder.sessions[1].rates = 0x3C
        h.recorder.sessions[1].move(to: .streaming)
        XCTAssertEqual(h.defaults.object(forKey: "ldacRates.\(xm4.id)") as? Int, 0x3C, "a stream overwrites the 0")
        XCTAssertEqual(h.controller.selected?.ldacSampleRates, 0x3C)
        h.controller.setEnabled(false)
    }

    func testInUseEndpointsDoNotPoisonCache() async {
        let h = Harness()
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        h.link.connected = [false, true]
        h.recorder.sessions[0].sinkCount = 0              // every sink endpoint in use (multipoint, another host)
        h.recorder.sessions[0].move(to: .failed, error: HBSessionError(.errorNoHiResCodec))
        guard case .error(let message) = h.controller.phase else { return XCTFail("phase \(h.controller.phase)") }
        XCTAssertTrue(message.contains("busy"), message)
        XCTAssertNil(h.defaults.object(forKey: "ldacRates.\(xm4.id)"), "nothing learned about LDAC")
        XCTAssertNil(h.controller.selected?.ldacSampleRates)
        h.directory.devices.append(xm4Output)
        await spin(until: { !h.controller.isReturningHeadphones })
        XCTAssertNil(h.controller.selected?.ldacSampleRates)
        XCTAssertTrue(h.controller.canEnable)

        // LDAC present but not at 48 kHz stereo: not "no LDAC" either
        h.controller.setEnabled(true)
        h.link.connected = [false, true]
        h.recorder.sessions[1].sinkCount = 2
        h.recorder.sessions[1].rates = 0x20
        h.recorder.sessions[1].move(to: .failed, error: HBSessionError(.errorNoHiResCodec))
        XCTAssertEqual(h.controller.phase, .error("The headphones don't support LDAC at 48 kHz stereo"))
        XCTAssertNil(h.defaults.object(forKey: "ldacRates.\(xm4.id)"))
        h.directory.devices.append(xm4Output)
        await spin(until: { !h.controller.isReturningHeadphones })
    }

    // MARK: - Codecs

    func testDefaultCodecPrefersLDAC() {
        let h = Harness()
        h.controller.refreshHeadphones()
        XCTAssertEqual(h.controller.codec, .ldac, "unknown headphones: LDAC first")

        h.cacheCaps(CodecCapabilities(ldacRates: 0x3C, aptxHDRates: 0x30, aptxHDChannels: 0x02))
        var c = h.makeController()
        c.refreshHeadphones()
        XCTAssertEqual(c.codec, .ldac, "both offered: LDAC")

        h.cacheCaps(CodecCapabilities(aptxHDRates: 0x30, aptxHDChannels: 0x02))
        c = h.makeController()
        c.refreshHeadphones()
        XCTAssertEqual(c.codec, .aptxHD, "aptX HD only")

        h.cacheCaps(CodecCapabilities(ldacRates: 0x3C, aptxHDRates: 0x30, aptxHDChannels: 0x02))
        h.defaults.set("aptxHD", forKey: "codec.\(xm4.id)")
        c = h.makeController()
        c.refreshHeadphones()
        XCTAssertEqual(c.codec, .aptxHD, "the user's saved choice wins")
        c.codec = .ldac
        XCTAssertEqual(h.defaults.string(forKey: "codec.\(xm4.id)"), "ldac", "a choice is persisted per address")
    }

    func testCodecPickerHiddenForSingleCodec() {
        let h = Harness()
        h.controller.refreshHeadphones()
        XCTAssertEqual(h.controller.availableCodecs, [], "unknown until a session has asked")
        XCTAssertFalse(h.controller.showsCodecPicker)

        h.cacheCaps(CodecCapabilities(ldacRates: 0x3C))
        var c = h.makeController()
        c.refreshHeadphones()
        XCTAssertEqual(c.availableCodecs, [.ldac])
        XCTAssertFalse(c.showsCodecPicker, "XM4: LDAC only, no picker")

        h.cacheCaps(CodecCapabilities(ldacRates: 0x3C, aptxHDRates: 0x30, aptxHDChannels: 0x02))
        c = h.makeController()
        c.refreshHeadphones()
        XCTAssertEqual(c.availableCodecs, [.ldac, .aptxHD])
        XCTAssertTrue(c.showsCodecPicker)
    }

    func testCodecCapsAreCachedFromTheSession() async {
        let h = Harness()
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        h.recorder.sessions[0].rates = 0x3C
        h.recorder.sessions[0].aptxRates = 0x30
        h.recorder.sessions[0].aptxChannels = 0x02
        h.recorder.sessions[0].move(to: .streaming)
        XCTAssertEqual(h.controller.availableCodecs, [.ldac, .aptxHD])
        XCTAssertTrue(h.controller.showsCodecPicker, "LDAC first, aptX HD later: both seen, the picker shows")
        let data = h.defaults.data(forKey: "codecCaps.\(xm4.id)")
        XCTAssertEqual(data.flatMap { try? JSONDecoder().decode(CodecCapabilities.self, from: $0) },
                       CodecCapabilities(ldacRates: 0x3C, aptxHDRates: 0x30, aptxHDChannels: 0x02))
        h.link.connected = [false, true]
        h.controller.setEnabled(false)
        h.directory.devices.append(xm4Output)
        await spin(until: { h.controller.phase == .off })
    }

    func testCodecCapsAreReplacedByTheStartsCompleteDiscovery() async {
        let h = Harness()
        h.cacheCaps(CodecCapabilities(ldacRates: 0x3C, aptxHDRates: 0x30, aptxHDChannels: 0x02))
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        let session = h.recorder.sessions[0]
        session.rates = 0x3C                                // the headphones no longer offer aptX HD
        session.move(to: .streaming)                        // the start's sweep asked every endpoint
        XCTAssertEqual(h.controller.availableCodecs, [.ldac], "replaced")
        XCTAssertEqual(h.cachedCaps(), CodecCapabilities(ldacRates: 0x3C))
        h.link.connected = [false, true]
        h.controller.setEnabled(false)
        h.directory.devices.append(xm4Output)
        await spin(until: { h.controller.phase == .off })
    }

    func testCodecCapsFromAReopenOrAnIncompleteSweepAreMergedNotReplaced() async {
        let h = Harness()
        h.cacheCaps(CodecCapabilities(ldacRates: 0x3C, aptxHDRates: 0x30, aptxHDChannels: 0x02))
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        let session = h.recorder.sessions[0]
        session.rates = 0x0C                                // only 88.2/96 kHz seen …
        session.complete = false                            // … and not every endpoint answered
        session.move(to: .streaming)
        XCTAssertEqual(h.controller.availableCodecs, [.ldac, .aptxHD], "an incomplete sweep forgets nothing")
        XCTAssertEqual(h.cachedCaps(), CodecCapabilities(ldacRates: 0x3C, aptxHDRates: 0x30, aptxHDChannels: 0x02))
        session.rates = 0x3C
        session.complete = true
        session.move(to: .streaming)                        // back from a reopen: its sweep missed the busy aptX HD endpoint
        XCTAssertEqual(h.controller.availableCodecs, [.ldac, .aptxHD], "merged, not replaced")
        XCTAssertEqual(h.cachedCaps(), CodecCapabilities(ldacRates: 0x3C, aptxHDRates: 0x30, aptxHDChannels: 0x02))
        h.link.connected = [false, true]
        h.controller.setEnabled(false)
        h.directory.devices.append(xm4Output)
        await spin(until: { h.controller.phase == .off })
    }

    func testIncompleteSweepStillTeachesWhatItFound() async {
        let h = Harness()
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        let session = h.recorder.sessions[0]
        session.rates = 0x3C
        session.complete = false
        session.move(to: .streaming)
        XCTAssertEqual(h.cachedCaps(), CodecCapabilities(ldacRates: 0x3C), "added to the (empty) cache")
        h.link.connected = [false, true]
        h.controller.setEnabled(false)
        h.directory.devices.append(xm4Output)
        await spin(until: { h.controller.phase == .off })
    }

    func testStageOneManualQualityIsKeptOnUpgrade() {
        let h = Harness()
        h.defaults.removeObject(forKey: "qualityMode")
        h.defaults.set(LDACQuality.mq.rawValue, forKey: "defaultQuality")   // all stage 1 saved
        let c = h.makeController()
        XCTAssertEqual(c.qualityMode, .manual(.mq), "the stage-1 choice stays, not silently Auto")
        XCTAssertEqual(c.quality, .mq)
        XCTAssertEqual(h.makeController().qualityMode, .manual(.mq), "and is saved as the mode")
        h.defaults.removeObject(forKey: "qualityMode")
        h.defaults.removeObject(forKey: "defaultQuality")
        XCTAssertEqual(h.makeController().qualityMode, .auto, "a fresh install: Auto")
    }

    func testStartDelayKnobComesFromTheInjectedDefaults() {
        let h = Harness()
        h.controller.refreshHeadphones()
        h.defaults.set(12.0, forKey: "startDelayAfterTakeover")
        h.controller.setEnabled(true)
        XCTAssertEqual(h.recorder.sessions.last?.startDelayAfterTakeover, 12)
        XCTAssertEqual(SessionController.startDelay(.infinity), 0)
        XCTAssertEqual(SessionController.startDelay(.nan), 0)
        XCTAssertEqual(SessionController.startDelay(-3), 0)
        XCTAssertEqual(SessionController.startDelay(600), 60)
        XCTAssertEqual(SessionController.startDelay(7.5), 7.5)
    }

    func testCodecSwitchRestartsSessionCleanly() async {
        let h = Harness()
        h.cacheCaps(CodecCapabilities(ldacRates: 0x3C, aptxHDRates: 0x30, aptxHDChannels: 0x02))
        h.capture.sampleRate = 96_000
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        let session = h.recorder.sessions[0]
        XCTAssertEqual(session.startedCodec?.isLDAC, true)
        XCTAssertEqual(session.startedBit, LDACSampleRate.hz96000.avdtpBit)
        session.move(to: .streaming)
        XCTAssertEqual(h.controller.streamer?.isAutoQualityActive, true)

        h.controller.codec = .aptxHD
        XCTAssertEqual(session.switchedCodecs.map(\.isAptXHD), [true], "the stream is closed and renegotiated")
        XCTAssertEqual(h.capture.limits.last, [44_100, 48_000], "the capture is held at aptX HD's rates")
        XCTAssertEqual(session.negotiatedSampleRateBit, LDACSampleRate.hz48000.avdtpBit)
        XCTAssertEqual(h.controller.phase, .streaming)
        session.move(to: .streaming)

        XCTAssertEqual(h.recorder.sessions.count, 1, "same link, same session: no takeover again")
        XCTAssertFalse(session.stopCalled)
        XCTAssertFalse(session.restoredSystemAudio, "the headphones were never handed back to macOS")
        XCTAssertFalse(h.controller.isReturningHeadphones)
        XCTAssertEqual(h.directory.defaultOutput, hiresBuddy.id, "the output stays on HiRes Buddy")
        XCTAssertEqual(h.controller.phase, .streaming)
        XCTAssertEqual(h.controller.streamer?.codec, .aptxHD)
        XCTAssertEqual(h.controller.streamer?.isAutoQualityActive, false, "Auto is LDAC-only")
        XCTAssertEqual(h.controller.qualityMode, .auto, "the saved Auto is kept")
        XCTAssertEqual(h.makeController().qualityMode, .auto)
        XCTAssertEqual(h.defaults.string(forKey: "codec.\(xm4.id)"), "aptxHD")

        h.controller.codec = .ldac                          // and back
        XCTAssertEqual(session.switchedCodecs.map(\.isLDAC), [false, true])
        XCTAssertEqual(h.capture.limits.last, [44_100, 48_000, 88_200, 96_000])
        session.move(to: .streaming)
        XCTAssertEqual(h.controller.streamer?.isAutoQualityActive, true, "Auto again on LDAC")

        h.link.connected = [false, true]
        h.controller.setEnabled(false)
        h.directory.devices.append(xm4Output)
        await spin(until: { h.controller.phase == .off })
    }

    func testCodecSwitchThatCannotStartIsReverted() async {
        let h = Harness()
        h.cacheCaps(CodecCapabilities(ldacRates: 0x3C, aptxHDRates: 0x30, aptxHDChannels: 0x02))
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        let session = h.recorder.sessions[0]
        session.move(to: .streaming)
        session.refusesSwitch = true
        h.controller.streamer?.codecRetryDelay = 0.1
        h.controller.codec = .aptxHD
        XCTAssertEqual(h.controller.codec, .ldac, "the picker goes back")
        XCTAssertEqual(h.defaults.string(forKey: "codec.\(xm4.id)"), "ldac")
        XCTAssertEqual(h.capture.limits.last, [44_100, 48_000, 88_200, 96_000], "the capture keeps LDAC's rates")
        await spin(until: { false }, timeout: 0.3)          // the one retry fails too
        XCTAssertEqual(h.controller.codec, .ldac)
        XCTAssertEqual(h.controller.phase, .streaming)
        session.refusesSwitch = false
        h.controller.codec = .aptxHD                        // the user tries again later: it works
        XCTAssertEqual(session.switchedCodecs.map(\.isAptXHD), [true])
        session.move(to: .streaming)
        XCTAssertEqual(h.controller.codec, .aptxHD)
        h.link.connected = [false, true]
        h.controller.setEnabled(false)
        h.directory.devices.append(xm4Output)
        await spin(until: { h.controller.phase == .off })
    }

    func testCodecFallbackToAptXHDWhenLDACMissing() async {
        let h = Harness()
        h.controller.refreshHeadphones()
        XCTAssertEqual(h.controller.codec, .ldac)
        h.controller.setEnabled(true)
        XCTAssertEqual(h.controller.statusLine, "Connecting over LDAC…")
        let first = h.recorder.sessions[0]
        XCTAssertEqual(first.startedCodec?.isLDAC, true)
        first.sinkCount = 3                                 // FreeBuds-like: SBC, AAC, aptX HD — no LDAC
        first.aptxRates = 0x30
        first.aptxChannels = 0x02
        h.link.connected = [false, true]                    // the failure's restore drops the link, macOS reconnects
        first.move(to: .failed, error: HBSessionError(.errorNoHiResCodec))

        XCTAssertEqual(h.controller.phase, .connecting, "not an error: retrying with aptX HD")
        XCTAssertEqual(h.controller.statusLine, "No LDAC — connecting over aptX HD…")
        XCTAssertEqual(h.controller.availableCodecs, [.aptxHD])
        h.directory.devices.append(xm4Output)
        await spin(until: { h.recorder.sessions.count == 2 })
        XCTAssertEqual(h.recorder.sessions.count, 2, "a new session once the headphones are back")
        let second = h.recorder.sessions[1]
        XCTAssertEqual(second.startedCodec?.isAptXHD, true)
        XCTAssertEqual(h.controller.codec, .aptxHD)
        XCTAssertNil(h.defaults.string(forKey: "codec.\(xm4.id)"), "an automatic fallback is not a user choice")
        XCTAssertEqual(h.capture.limits.last, [44_100, 48_000])
        second.sinkCount = 3                                // the aptX HD session sees the same endpoints
        second.aptxRates = 0x30
        second.aptxChannels = 0x02
        second.move(to: .streaming)
        XCTAssertEqual(h.controller.phase, .streaming)
        XCTAssertEqual(h.controller.streamer?.stats.codecName, "aptX HD")

        h.link.connected = [false, true]
        h.controller.setEnabled(false)
        h.directory.devices.append(xm4Output)
        await spin(until: { h.controller.phase == .off })
        let relaunched = h.makeController()
        relaunched.refreshHeadphones()
        XCTAssertEqual(relaunched.codec, .aptxHD, "next time aptX HD straight away (cached capabilities)")
    }

    func testNoFallbackWhenNeitherCodecIsOffered() async {
        let h = Harness()
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        h.recorder.sessions[0].sinkCount = 2
        h.link.connected = [false, true]
        h.recorder.sessions[0].move(to: .failed, error: HBSessionError(.errorNoHiResCodec))
        XCTAssertEqual(h.controller.phase, .error("The headphones don't support Hi-Res codecs"))
        h.directory.devices.append(xm4Output)
        await spin(until: { !h.controller.isReturningHeadphones })
        XCTAssertEqual(h.recorder.sessions.count, 1, "no retry")
    }

    func testAptXHDStreamCapsTheSourceRateTo48k() async {
        let h = Harness()
        h.cacheCaps(CodecCapabilities(aptxHDRates: 0x30, aptxHDChannels: 0x02))
        h.capture.sampleRate = 96_000
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        let session = h.recorder.sessions[0]
        XCTAssertEqual(session.startedCodec?.isAptXHD, true)
        XCTAssertEqual(h.capture.limits, [[44_100, 48_000]])
        XCTAssertEqual(session.startedBit, LDACSampleRate.hz48000.avdtpBit)
        session.move(to: .streaming)
        XCTAssertEqual(h.controller.statusLine, "aptX HD · streaming", "before the first stats: the chosen codec")
        h.capture.changeRate(to: 96_000)                    // even if the source reported it, the stream stays at 48
        XCTAssertEqual(session.reconfiguredBits, [])
        XCTAssertEqual(h.controller.streamer?.sampleRate, .hz48000)
        h.link.connected = [false, true]
        h.controller.setEnabled(false)
        h.directory.devices.append(xm4Output)
        await spin(until: { h.controller.phase == .off })
    }

    func testRefreshPrefersAConnectedPairOverADisconnectedAutoPick() {
        let budsA = Headphones(id: "aa-aa-aa-aa-aa-aa", name: "A", isConnected: true, ldacSampleRates: nil)
        let budsB = Headphones(id: "bb-bb-bb-bb-bb-bb", name: "B", isConnected: false, ldacSampleRates: nil)
        let h = Harness(paired: [budsA, budsB])
        h.controller.refreshHeadphones()
        XCTAssertEqual(h.controller.selected?.id, budsA.id)
        h.paired = [Headphones(id: budsA.id, name: "A", isConnected: false, ldacSampleRates: nil),
                    Headphones(id: budsB.id, name: "B", isConnected: true, ldacSampleRates: nil)]
        h.controller.refreshHeadphones()
        XCTAssertEqual(h.controller.selected?.id, budsB.id, "the automatic pick follows the connected pair")

        h.controller.selectHeadphones(h.controller.headphones[0])   // a manual choice of the disconnected one
        h.controller.refreshHeadphones()
        XCTAssertEqual(h.controller.selected?.id, budsA.id, "a manual choice stays")
    }

    // MARK: - Fast failures

    func testPrivateAPIUnavailableShowsErrorImmediately() async {
        var timing = Harness.fastTiming
        timing.reconnectTimeout = 30
        let h = Harness(timing: timing)
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        let session = h.recorder.sessions[0]
        session.didTakeOver = false                         // the preflight failed before any takeover
        h.directory.devices.append(xm4Output)               // so the headphones' output never went away

        let failedAt = Date()
        session.move(to: .failed, error: NSError(
            domain: HBErrorDomain, code: HBSessionError.errorPrivateAPIUnavailable.rawValue,
            userInfo: [NSLocalizedDescriptionKey: "private Bluetooth API unavailable"]))
        XCTAssertLessThan(Date().timeIntervalSince(failedAt), 1)
        guard case .error(let message) = h.controller.phase else { return XCTFail("phase \(h.controller.phase)") }
        XCTAssertTrue(message.contains("code 7"), message)
        XCTAssertFalse(h.controller.isReturningHeadphones, "no takeover: no wait for a reconnect")
        XCTAssertNil(h.controller.streamer)
        XCTAssertEqual(h.directory.defaultOutput, xm4Output.id, "output restored")
        XCTAssertEqual(h.controller.statusLine, message)
        XCTAssertNil(h.controller.statusNote)
        XCTAssertTrue(h.controller.canEnable, "a retry is possible at once")
        XCTAssertFalse(session.stopCalled)
    }

    func testNoHiResCodecFailsAfterTakeoverShowsErrorWhileReturning() async {
        var timing = Harness.fastTiming
        timing.reconnectTimeout = 30
        let h = Harness(timing: timing)
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        let session = h.recorder.sessions[0]
        session.sinkCount = 2                               // DISCOVER: SBC and AAC sinks only
        session.rates = 0

        let failedAt = Date()
        session.move(to: .failed, error: HBSessionError(.errorNoHiResCodec))
        XCTAssertLessThan(Date().timeIntervalSince(failedAt), 1)
        XCTAssertEqual(h.controller.phase, .error("The headphones don't support Hi-Res codecs"))
        XCTAssertNotEqual(h.directory.defaultOutput, hiresBuddy.id, "output restored at once")
        XCTAssertTrue(h.controller.isReturningHeadphones, "took over: the headphones are on their way back")
        XCTAssertEqual(h.controller.statusLine, "The headphones don't support Hi-Res codecs", "the error, not 'Returning…'")
        XCTAssertEqual(h.controller.statusNote, "returning the headphones…")

        h.link.connected = [false, true]                    // the restore hook drops the link, macOS reconnects
        h.directory.devices.append(xm4Output)
        await spin(until: { !h.controller.isReturningHeadphones })
        XCTAssertFalse(h.controller.isReturningHeadphones)
        XCTAssertLessThan(Date().timeIntervalSince(failedAt), 2, "back with the reconnect, not after 30 s")
        XCTAssertEqual(h.directory.defaultOutput, xm4Output.id)
        XCTAssertEqual(h.controller.phase, .error("The headphones don't support Hi-Res codecs"))
        XCTAssertNil(h.controller.statusNote)
    }

    func testNoHiResCodecBeforeAnyTakeoverFailsFast() async {
        var timing = Harness.fastTiming
        timing.reconnectTimeout = 30
        let h = Harness(timing: timing)
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        let session = h.recorder.sessions[0]
        session.didTakeOver = false                         // the session paged the headphones itself
        session.sinkCount = 2
        session.rates = 0
        h.directory.devices.append(xm4Output)

        let failedAt = Date()
        session.move(to: .failed, error: HBSessionError(.errorNoHiResCodec))
        XCTAssertLessThan(Date().timeIntervalSince(failedAt), 1)
        XCTAssertEqual(h.controller.phase, .error("The headphones don't support Hi-Res codecs"))
        XCTAssertFalse(h.controller.isReturningHeadphones, "no restore ran: nothing to wait for")
        XCTAssertEqual(h.directory.defaultOutput, xm4Output.id)
        XCTAssertNil(h.controller.statusNote)
        XCTAssertEqual(h.defaults.object(forKey: "ldacRates.\(xm4.id)") as? Int, 0, "the verdict is still cached")
    }

    func testDeadTransportWithoutTakeoverWaitsForTheReturn() async {
        var timing = Harness.fastTiming
        timing.reconnectTimeout = 30
        let h = Harness(timing: timing)
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        let session = h.recorder.sessions[0]
        session.didTakeOver = false                         // the session paged the headphones itself
        session.move(to: .streaming)
        h.link.connected = [true]                           // sticky (one value): link up, not "the headphones left"
        session.dropTransportPeer()                         // writes fail: the Streamer ends the stream itself
        await spin(until: {
            h.capture.feed(frames: 480)                     // 10 ms of audio per 10 ms tick: real time
            return h.controller.phase != .streaming
        }, timeout: 5)
        XCTAssertEqual(h.controller.phase, .error("The headphones disconnected"))
        XCTAssertTrue(session.stopCalled, "the Streamer stopped the session: its restore hook ran")
        XCTAssertTrue(h.controller.isReturningHeadphones, "so the reconnect is waited for")
        XCTAssertFalse(h.controller.canEnable, "no retry mid-restore")
        XCTAssertEqual(h.directory.defaultOutput, speakers.id, "first restore: the fallback")
        XCTAssertEqual(h.controller.statusNote, "returning the headphones…")

        h.link.connected = [false, true]
        h.directory.devices.append(xm4Output)
        await spin(until: { !h.controller.isReturningHeadphones })
        XCTAssertFalse(h.controller.isReturningHeadphones)
        XCTAssertEqual(h.directory.defaultOutput, xm4Output.id, "second restore: the headphones")
    }

    func testStreamerFailureWithLinkDownTakesTheLeftBranch() async {
        var timing = Harness.fastTiming
        timing.reconnectTimeout = 30
        let h = Harness(timing: timing)                     // default 5 s short wait
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        let session = h.recorder.sessions[0]
        session.move(to: .streaming)
        session.restoreSkipped = true                       // powered off mid-stream: the stop skips the restore
        h.link.connected = [false]
        h.capture.fail(HBError.sampleRateChanged(expected: 48000, actual: 96000))   // a StreamFailure, not HB domain
        XCTAssertTrue(session.stopCalled)
        guard case .error = h.controller.phase else { return XCTFail("phase \(h.controller.phase)") }
        XCTAssertTrue(h.controller.isReturningHeadphones, "the short wait, not an immediate end")
        XCTAssertTrue(h.controller.headphonesLeft)
        XCTAssertNil(h.controller.statusNote, "nothing is being returned")
        XCTAssertEqual(h.directory.defaultOutput, speakers.id, "fallback at once")

        h.link.connected = [true]                           // they come back by themselves
        h.directory.devices.append(xm4Output)
        await spin(until: { !h.controller.isReturningHeadphones })
        XCTAssertFalse(h.controller.isReturningHeadphones)
        XCTAssertEqual(h.directory.defaultOutput, xm4Output.id, "the output is re-applied once they are back")
    }

    func testStreamFailureWithoutTakeoverStillWaitsForTheReturn() async {
        let h = Harness()
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        h.recorder.sessions[0].didTakeOver = false          // the headphones were not connected at enable
        h.recorder.sessions[0].move(to: .streaming)
        h.link.connected = [true]
        h.capture.fail(HBError.sampleRateChanged(expected: 48000, actual: 96000))
        XCTAssertTrue(h.recorder.sessions[0].stopCalled, "the Streamer stopped the session: its restore hook runs")
        XCTAssertTrue(h.controller.isReturningHeadphones, "so the reconnect is still waited for")
        h.link.connected = [false, true]
        h.directory.devices.append(xm4Output)
        await spin(until: { !h.controller.isReturningHeadphones })
        XCTAssertEqual(h.directory.defaultOutput, xm4Output.id)
    }

    func testReturningAfterAStopShowsOnlyTheReturn() async {
        let h = Harness()
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        h.recorder.sessions[0].move(to: .streaming)
        h.link.connected = [true]
        h.controller.setEnabled(false)
        XCTAssertTrue(h.controller.isReturningHeadphones)
        XCTAssertEqual(h.controller.statusLine, "Returning the headphones to macOS…")
        XCTAssertNil(h.controller.statusNote)
        h.link.connected = [false, true]
        h.directory.devices.append(xm4Output)
        await spin(until: { h.controller.phase == .off })
    }

    func testDriverInstallFailureStopsAtOnce() async {
        let h = Harness(installer: { throw DriverInstaller.Failure.failed("cancelled") })
        h.controller.installDriver()
        await spin(until: { !h.controller.isInstallingDriver }, timeout: 0.5)
        XCTAssertFalse(h.controller.isInstallingDriver, "no 10 s of polling after a failed install")
        XCTAssertNotNil(h.controller.driverInstallError)
    }

    func testDriverInstallEndsOnceTheDeviceAppears() async {
        let directory = FakeDirectory([speakers, xm4Output], defaultOutput: xm4Output.id)
        let h = Harness(directory: directory, installer: { directory.devices.append(hiresBuddy) })
        XCTAssertFalse(h.controller.driverInstalled)
        h.controller.installDriver()
        XCTAssertTrue(h.controller.isInstallingDriver)
        await spin(until: { !h.controller.isInstallingDriver })
        XCTAssertFalse(h.controller.isInstallingDriver, "no 10 s of polling once the device is there")
        XCTAssertTrue(h.controller.driverInstalled)
        XCTAssertNil(h.controller.driverInstallError)
    }

    func testLaunchRestoresAnOutputLeftOnHiResBuddy() {
        let h = Harness()
        h.defaults.set(xm4Output.uid, forKey: OutputDeviceSwitcher.Keys.previousUID)   // written by the crashed run
        h.defaults.set(xm4Output.name, forKey: OutputDeviceSwitcher.Keys.previousName)
        h.directory.defaultOutput = hiresBuddy.id
        let relaunched = h.makeController()
        relaunched.restoreStuckOutput()
        XCTAssertEqual(h.directory.defaultOutput, xm4Output.id)
        XCTAssertNil(h.defaults.string(forKey: OutputDeviceSwitcher.Keys.previousUID))
    }

    func testEnablePersistsThePreviousOutput() async {
        let h = Harness()
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        XCTAssertEqual(h.defaults.string(forKey: OutputDeviceSwitcher.Keys.previousUID), xm4Output.uid)
        h.controller.setEnabled(false)
    }

    func testDescribeIncludesTheCodeForOpenFailures() {
        let open = NSError(domain: HBErrorDomain, code: HBSessionError.errorChannelOpenFailed.rawValue,
                           userInfo: [NSLocalizedDescriptionKey: "signaling channel open failed after 10 attempts"])
        let text = SessionController.describe(open)
        XCTAssertTrue(text.contains("code 4") && text.contains("after 10 attempts"), text)
        let api = NSError(domain: HBErrorDomain, code: HBSessionError.errorPrivateAPIUnavailable.rawValue,
                          userInfo: [NSLocalizedDescriptionKey: "private Bluetooth API unavailable"])
        XCTAssertTrue(SessionController.describe(api).contains("code 7"), SessionController.describe(api))
    }

    // MARK: - Default output while streaming

    func testSystemOutputChangeDuringStreamIsReapplied() async {
        let h = Harness()
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        h.recorder.sessions[0].move(to: .streaming)
        XCTAssertTrue(h.directory.isWatching)

        h.directory.announceDeviceListChange()   // a device came or went...
        h.clock.now += 0.5
        h.directory.systemSetsDefault(speakers.id)   // ...and coreaudiod picked the speakers on its own
        XCTAssertEqual(h.directory.defaultOutput, hiresBuddy.id, "HiRes Buddy is put back at once")
        XCTAssertNil(h.controller.outputDiverted, "nothing to ask the user")

        // At most 3 automatic re-applies per stream: then it is surfaced instead of fought.
        for _ in 0..<2 {
            h.directory.announceDeviceListChange()
            h.directory.systemSetsDefault(speakers.id)
            XCTAssertEqual(h.directory.defaultOutput, hiresBuddy.id)
        }
        h.directory.announceDeviceListChange()
        h.directory.systemSetsDefault(speakers.id)
        XCTAssertEqual(h.directory.defaultOutput, speakers.id, "the 4th time is left alone")
        XCTAssertEqual(h.controller.outputDiverted, speakers.name)
        h.controller.reapplyOutput()
        XCTAssertNil(h.controller.outputDiverted)

        // The headphones stay the output to come back to (the re-applies did not remember the speakers).
        h.link.connected = [false, true]
        h.controller.setEnabled(false)
        XCTAssertFalse(h.directory.isWatching, "listeners removed on stop")
        h.directory.devices.append(xm4Output)
        await spin(until: { h.controller.phase == .off })
        XCTAssertEqual(h.directory.defaultOutput, xm4Output.id)
    }

    func testManualOutputChangeDuringStreamIsSurfaced() async {
        let h = Harness()
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        h.recorder.sessions[0].move(to: .streaming)

        h.directory.announceDeviceListChange()
        h.clock.now += 2.5   // long after any device change: the user's own pick
        h.directory.systemSetsDefault(speakers.id)
        XCTAssertEqual(h.directory.defaultOutput, speakers.id, "not taken back automatically")
        XCTAssertEqual(h.controller.outputDiverted, "MacBook Pro Speakers")

        h.controller.reapplyOutput()
        XCTAssertEqual(h.directory.defaultOutput, hiresBuddy.id)
        XCTAssertNil(h.controller.outputDiverted)

        h.directory.systemSetsDefault(speakers.id)
        XCTAssertEqual(h.controller.outputDiverted, speakers.name)
        h.link.connected = [false, true]
        h.controller.setEnabled(false)
        XCTAssertNil(h.controller.outputDiverted, "cleared when the stream ends")
        XCTAssertFalse(h.directory.isWatching)
        await spin(until: { h.controller.phase == .off })
    }

    func testOutputMovingToANonOutputDeviceClearsTheNotice() async {
        let h = Harness()
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        h.recorder.sessions[0].move(to: .streaming)
        h.clock.now += 5
        h.directory.systemSetsDefault(speakers.id)
        XCTAssertEqual(h.controller.outputDiverted, speakers.name)
        h.directory.systemSetsDefault(99)                  // not an output device (or gone): nothing to point at
        XCTAssertNil(h.controller.outputDiverted)
        h.directory.systemSetsDefault(speakers.id)
        XCTAssertEqual(h.controller.outputDiverted, speakers.name)
        h.directory.systemSetsDefault(AudioDeviceID(kAudioObjectUnknown))
        XCTAssertNil(h.controller.outputDiverted)
        h.link.connected = [false, true]
        h.controller.setEnabled(false)
        await spin(until: { h.controller.phase == .off })
    }

    func testBitrateHistoryRecordsSamplesAndClearsOnStop() async {
        let h = Harness()
        h.controller.refreshHeadphones()
        h.controller.setEnabled(true)
        h.recorder.sessions[0].move(to: .streaming)

        await spin(until: {
            h.capture.feed(frames: 480)
            return !h.controller.bitrateHistory.samples.isEmpty
        }, timeout: 3)
        XCTAssertFalse(h.controller.bitrateHistory.samples.isEmpty)
        XCTAssertEqual(h.controller.bitrateHistory.samples.last?.targetKbps, h.controller.stats?.nominalBitrateKbps)

        h.link.connected = [false, true]
        h.controller.setEnabled(false)
        XCTAssertTrue(h.controller.bitrateHistory.samples.isEmpty, "history clears when the stream stops")
        h.directory.devices.append(xm4Output)
        await spin(until: { h.controller.phase == .off })
    }

    /// Yields the main actor (the controller's timers run on the main queue) until `done` or the timeout.
    private func spin(until done: () -> Bool, timeout: TimeInterval = 3) async {
        let end = Date(timeIntervalSinceNow: timeout)
        while !done() && Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
    }
}

private let speakers = AudioDeviceInfo(id: 1, uid: "BuiltInSpeakerDevice", name: "MacBook Pro Speakers", isBuiltIn: true)
private let xm4Output = AudioDeviceInfo(id: 2, uid: "94-DB-56-E1-43-75:output", name: "WH-1000XM4", isBuiltIn: false)
private let hiresBuddy = AudioDeviceInfo(id: 3, uid: "HiResBuddy_UID", name: "HiRes Buddy", isBuiltIn: false)
/// As `pairedA2DPDevices` lists them: LDAC support unknown.
private let xm4 = Headphones(id: "94-db-56-e1-43-75", name: "WH-1000XM4", isConnected: true, ldacSampleRates: nil)

private let offline = Headphones(id: "11-22-33-44-55-66", name: "Old Buds", isConnected: false, ldacSampleRates: nil)

/// A controller wired to fakes: the headphones' output is default at start and vanishes during the stream.
@MainActor
private final class Harness {
    let directory: FakeDirectory
    let capture = FakeCapture()
    let link = FakeLink()
    private let settings = TemporaryDefaults()
    var defaults: UserDefaults { settings.defaults }
    let recorder = SessionRecorder()
    let clock = FakeClock()
    var controller: SessionController!
    /// What `listPaired` returns; tests may change it between refreshes.
    var paired: [Headphones]
    private let installer: @MainActor () async throws -> Void
    private let timing: SessionController.Timing

    static let fastTiming = SessionController.Timing(reconnectPoll: 0.01, restoreRetry: 0.01, closeTimeout: 0.5)

    init(paired: [Headphones] = [xm4],
         directory: FakeDirectory = FakeDirectory([speakers, xm4Output, hiresBuddy], defaultOutput: xm4Output.id),
         installer: @escaping @MainActor () async throws -> Void = {}, timing: SessionController.Timing = fastTiming) {
        self.directory = directory
        self.paired = paired
        self.installer = installer
        self.timing = timing
        controller = makeController()
    }

    /// A controller over the same fakes and defaults (e.g. a relaunch).
    func makeController() -> SessionController {
        SessionController(
            defaults: defaults,
            listPaired: { [weak self] in self?.paired ?? [] },
            makeSession: { [directory, recorder] address in
                recorder.addresses.append(address)
                guard !recorder.rejectsAddress else { return nil }
                let s = FakeSession()
                s.onStart = { directory.devices.removeAll { $0.uid == xm4Output.uid } }   // takeover: the headphones' output goes
                recorder.sessions.append(s)
                return s
            },
            makeCapture: { [capture] in capture },
            switcher: OutputDeviceSwitcher(directory: directory, defaults: defaults),
            isConnected: { [link] _ in link.next() },
            requestMicrophone: { $0(true) },   // synchronous: the tests drive the phases step by step
            installer: installer,
            timing: timing,
            clock: { [clock] in clock.now })
    }
}

extension Harness {
    /// As a session would have left it: the codecs the headphones offered, cached per address.
    func cacheCaps(_ caps: CodecCapabilities, for address: String = xm4.id) {
        defaults.set(try! JSONEncoder().encode(caps), forKey: "codecCaps.\(address)")
    }

    /// What is cached for the address now.
    func cachedCaps(for address: String = xm4.id) -> CodecCapabilities? {
        defaults.data(forKey: "codecCaps.\(address)").flatMap { try? JSONDecoder().decode(CodecCapabilities.self, from: $0) }
    }
}

@MainActor
private final class SessionRecorder {
    var sessions: [FakeSession] = []
    var addresses: [String] = []
    /// As IOBluetoothDevice for a malformed address: there is no device to make a session on.
    var rejectsAddress = false
}

/// Answers isConnected from a script; the last value repeats.
@MainActor
private final class FakeLink {
    var connected: [Bool] = [true]
    func next() -> Bool { connected.count > 1 ? connected.removeFirst() : connected[0] }
}

private final class FakeDirectory: AudioDeviceDirectory {
    var devices: [AudioDeviceInfo]
    var defaultOutput: AudioDeviceID
    /// This many setDefaultOutput calls throw before they work again.
    var failingSets = 0

    init(_ devices: [AudioDeviceInfo], defaultOutput: AudioDeviceID) {
        self.devices = devices
        self.defaultOutput = defaultOutput
    }

    func outputDevices() -> [AudioDeviceInfo] { devices }
    func currentDefaultOutput() -> AudioDeviceID { defaultOutput }
    func setDefaultOutput(_ id: AudioDeviceID) throws {
        if failingSets > 0 {
            failingSets -= 1
            throw OutputDeviceError.coreAudio(-1)
        }
        defaultOutput = id
        defaultOutputChanged?()   // as CoreAudio: every change is announced, ours included
    }

    private var defaultOutputChanged: (() -> Void)?
    private var devicesChanged: (() -> Void)?
    var isWatching: Bool { defaultOutputChanged != nil }
    func startWatching(defaultOutputChanged: @escaping () -> Void, devicesChanged: @escaping () -> Void) {
        self.defaultOutputChanged = defaultOutputChanged
        self.devicesChanged = devicesChanged
    }
    func stopWatching() {
        defaultOutputChanged = nil
        devicesChanged = nil
    }

    /// As coreaudiod (or the user in Control Center) setting the default output.
    func systemSetsDefault(_ id: AudioDeviceID) {
        defaultOutput = id
        defaultOutputChanged?()
    }

    /// As coreaudiod announcing a device that appeared or went away.
    func announceDeviceListChange() { devicesChanged?() }
}

/// A clock the tests move by hand.
@MainActor
private final class FakeClock {
    var now: TimeInterval = 1000
}

private final class FakeCapture: PCMSource, RateFollowingSource {
    var onRateChange: ((Int) -> Void)?
    /// The device rate at enable (AudioCapture reads it).
    var sampleRate = 48_000
    private(set) var limits: [Set<Int>] = []
    /// As AudioCapture before start: a device rate outside the limit is set to 48 kHz.
    func limitRates(to rates: Set<Int>) {
        limits.append(rates)
        if !rates.contains(sampleRate) { sampleRate = 48_000 }
    }
    /// As AudioCapture when the player switches the device rate.
    func changeRate(to hz: Int) {
        sampleRate = hz
        onRateChange?(hz)
    }
    private var sink: ((UnsafeBufferPointer<Float>) -> Void)?
    private(set) var started = false
    private(set) var stopped = false
    var startError: (any Error)?
    private var failureHandler: (@MainActor (any Error) -> Void)?
    func start(_ sink: @escaping (UnsafeBufferPointer<Float>) -> Void) {
        started = true
        self.sink = sink
    }
    /// Pushes `frames` stereo frames of silence into the stream, as the capture callback would.
    func feed(frames: Int) {
        let block = [Float](repeating: 0, count: frames * 2)
        block.withUnsafeBufferPointer { sink?($0) }
    }
    func stop() { stopped = true }
    func onFailure(_ handler: @escaping @MainActor (any Error) -> Void) { failureHandler = handler }
    @MainActor func fail(_ error: Error) { failureHandler?(error) }
}

/// Moves only when told to (start stays in Idle); stop goes to Closed. Owns a socketpair as the transport.
private final class FakeSession: HBAVDTPSession {
    private var fds: [Int32]
    private var fakeState = HBSessionState.idle
    private(set) var startedBit: UInt8 = 0
    private(set) var stopCalled = false
    var onStart: (() -> Void)?
    var rates: UInt8 = 0
    var sinkCount = 0
    /// As after a takeover (connected headphones) unless a test says otherwise.
    var didTakeOver = true
    /// The session skipped its restore hook (link already down at the stop/failure).
    var restoreSkipped = false

    init() {
        var sig: [Int32] = [-1, -1], transport: [Int32] = [-1, -1]
        socketpair(AF_UNIX, SOCK_STREAM, 0, &sig)
        socketpair(AF_UNIX, SOCK_DGRAM, 0, &transport)
        fds = [sig[1], transport[0], transport[1]]   // the signaling peer stays open: EOF would fail the session
        super.init(signaling: HBL2CAPChannel(socketFD: sig[0], name: "fake-signaling")!, transportProvider: { _ in })
    }

    deinit { fds.filter { $0 >= 0 }.forEach { close($0) } }

    /// Closes the far end of the transport: the Streamer's writes start failing.
    func dropTransportPeer() {
        close(fds[2])
        fds[2] = -1
    }

    override var state: HBSessionState { fakeState }
    override var discoveredLDACRates: UInt8 { rates }
    override var discoveredSinkCount: UInt { UInt(sinkCount) }
    override var tookOver: Bool { didTakeOver }
    /// As the real session: restored on any stop, and on a failure after a takeover.
    override var restoredSystemAudio: Bool {
        !restoreSkipped && (stopCalled || (didTakeOver && fakeState == .failed))
    }
    override var transportFD: Int32 { fakeState == .streaming || fakeState == .suspended ? fds[1] : -1 }
    private(set) var reconfiguredBits: [UInt8] = []
    private var negotiatedBit: UInt8 = 0
    override var negotiatedSampleRateBit: UInt8 { negotiatedBit }

    private(set) var startedCodec: HBCodecConfig?
    private(set) var switchedCodecs: [HBCodecConfig] = []
    var aptxRates: UInt8 = 0
    var aptxChannels: UInt8 = 0
    /// Every free endpoint answered GET_CAPABILITIES (the real session asks them all before configuring).
    var complete = true
    override var discoveryComplete: Bool { complete }
    private var busy = false
    override var reconfiguring: Bool { busy }
    override var discoveredCapabilities: [String: NSNumber] {
        ["ldacRates": NSNumber(value: rates), "aptxHDRates": NSNumber(value: aptxRates),
         "aptxHDChannels": NSNumber(value: aptxChannels)]
    }

    override func start(withCodec codec: HBCodecConfig, sampleRateBit sfBit: UInt8) {
        onStart?()
        startedCodec = codec
        startedBit = sfBit
        negotiatedBit = sfBit
        move(to: .connecting)
    }

    /// The session cannot start a codec switch (busy).
    var refusesSwitch = false

    /// As the real session: Suspended at once (CLOSE); the test moves it on to Streaming (renegotiated).
    override func switchCodec(to codec: HBCodecConfig, sampleRateBit sfBit: UInt8) {
        guard !refusesSwitch else { return }
        switchedCodecs.append(codec)
        negotiatedBit = sfBit
        busy = true
        move(to: .suspended)
    }

    /// Accepted at once (no Suspended round trip): the Streamer just switches its encoder.
    override func reconfigure(withSampleRateBit sfBit: UInt8) {
        reconfiguredBits.append(sfBit)
        negotiatedBit = sfBit
    }

    override func stopAndRestoreSystemAudio() {
        stopCalled = true
        move(to: .closed)
    }

    func move(to state: HBSessionState, error: Error? = nil) {
        fakeState = state
        if state != .suspended { busy = false }
        delegate?.session(self, didChange: state, error: error)
    }
}
