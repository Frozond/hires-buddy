import importlib.util
import os
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
FIX = os.path.join(ROOT, "Tests", "Fixtures", "hci")
spec = importlib.util.spec_from_file_location("hci_report", os.path.join(ROOT, "scripts", "hci-report.py"))
hci = importlib.util.module_from_spec(spec)
spec.loader.exec_module(hci)


def run(name, addr=None):
    return hci.analyse(hci.parse_log(os.path.join(FIX, name)), addr)


class HciReportTests(unittest.TestCase):
    def testHciReportFindsAvdtpRetry(self):
        r = run("retry.log")
        # the retries at 12:00:00 (before enable) and 12:01:30 (after disable) are outside the window
        self.assertEqual(len(r["retries"]), 1)
        self.assertAlmostEqual(r["first_retry_s"], 11.65, places=2)  # from LDAC endpoint at 12:00:07.600
        self.assertEqual((r["downs"], r["ups"]), (1, 1))
        self.assertEqual(r["other_device"], [])
        self.assertIn("assumed from negotiation", r["window_label"])
        text = hci.render(r)
        self.assertIn("STATUS 559", text)
        self.assertIn("(AVDTP_Connect): 1", text)

    def testReportFlagsOtherDeviceAudio(self):
        r = run("other-device.log", "38:18:4c:aa:bb:cc")
        self.assertEqual(len(r["other_device"]), 2)
        self.assertEqual({e.addr for e in r["other_device"]}, {"04:99:b9:11:22:33"})
        self.assertIn("OTHER-DEVICE AUDIO", hci.render(r))

    def testAddressInferredFromEnableLine(self):
        r = run("other-device.log")
        self.assertEqual(r["addr"], "38:18:4c:aa:bb:cc")
        self.assertEqual(len(r["other_device"]), 2)

    def testAddressLessScoAndHfpQualityAreNotOtherDevice(self):
        r = run("other-device.log")
        kinds = {e.kind for e in r["events"]}
        self.assertIn("link-quality", kinds)  # HFP LinkQualityReport
        self.assertNotIn(None, {e.addr for e in r["other_device"]})

    def testNoStartLineCountsWholeLog(self):
        r = run("no-start.log")
        self.assertFalse(r["anchored"])
        self.assertEqual(len(r["retries"]), 1)
        self.assertIn("whole log", hci.render(r))

    def testMidnightRollover(self):
        r = run("midnight.log")
        self.assertEqual(len(r["retries"]), 1)
        self.assertAlmostEqual(r["first_retry_s"], 13.0, places=2)  # 23:59:52 -> 00:00:05
        self.assertAlmostEqual((r["stream_end"] - r["stream_start"]).total_seconds(), 18.0, places=2)
        self.assertTrue(all(e.t >= r["events"][0].t for e in r["events"]))

    def testAttemptAfterDisableDoesNotMoveWindow(self):
        r = run("late-attempt.log")
        self.assertEqual(r["window_label"], "stream start (assumed from negotiation)")
        self.assertAlmostEqual((r["stream_end"] - r["stream_start"]).total_seconds(), 8.0, places=2)
        self.assertEqual(len(r["retries"]), 1)  # the one after disable is outside

    def testCleanLogReportsNoRetries(self):
        r = run("clean.log")
        self.assertEqual(len(r["retries"]), 0)
        self.assertIsNone(r["first_retry_s"])
        self.assertEqual(r["other_device"], [])
        self.assertIn("(AVDTP_Connect): 0", hci.render(r))
        self.assertIn("none", hci.render(r))

    def testMultipleStreamsAreReportedSeparately(self):
        r = run("two-streams.log")
        self.assertEqual(len(r["streams"]), 2)
        self.assertEqual([len(x["retries"]) for x in r["streams"]], [0, 1])
        self.assertEqual(len(r["retries"]), 1)  # summary = last stream
        first = hci.analyse(hci.parse_log(os.path.join(FIX, "two-streams.log")), None, 1)
        self.assertEqual(len(first["retries"]), 0)
        text = hci.render(r)
        self.assertIn("#1", text)
        self.assertIn("stream 2 of 2", text)
        with self.assertRaises(ValueError):
            hci.analyse(hci.parse_log(os.path.join(FIX, "two-streams.log")), None, 3)


    def testTakeoverAfterEnableStaysInSameStream(self):
        # real order: SessionController logs `enable:` before HBAVDTPSession logs `taking over`
        # (here even with equal timestamps); each takeover belongs to its own enable's stream
        events = hci.parse_log(os.path.join(FIX, "takeover-after-enable.log"))
        r = hci.analyse(events, None, 1)
        self.assertEqual(len(r["streams"]), 2)
        starts = [r["events"][a].kind for a, _ in hci.split_streams(r["events"])]
        self.assertEqual(starts, ["app-enable", "app-enable"])
        self.assertEqual([len(x["retries"]) for x in r["streams"]], [1, 0])
        self.assertAlmostEqual(r["first_retry_s"], 12.0, places=2)  # from the endpoint at 18:00:02
        # a takeover with no open segment still opens one
        tk = [e for e in events if e.kind == "app-takeover"][:1]
        self.assertEqual(hci.split_streams(tk), [(0, 1)])

    def testABRStepsAndTheAppStreamingAndStoppedLines(self):
        r = run("abr.log")
        self.assertTrue(r["anchored"])
        self.assertEqual(r["window_label"], "stream start")  # the app's `streaming:` line, not a guess
        self.assertAlmostEqual(r["first_retry_s"], 10.5, places=2)  # from 16:00:03
        self.assertEqual(len(r["retries"]), 1)  # the one after `stopped` is outside
        self.assertAlmostEqual((r["stream_end"] - r["stream_start"]).total_seconds(), 57.0, places=2)
        # ABR: hq→q0, q0→q1 down; q1→q0, q0→sq up; the controller's sq→mq down; the drop-ceiling line is neither
        self.assertEqual((r["downs"], r["ups"]), (3, 2))
        kinds = [e.kind for e in r["events"]]
        self.assertIn("auto-other", kinds)
        self.assertEqual(kinds.count("app-streaming"), 1, "the session's 'reconfigured: streaming' is not the app's line")
        self.assertIn("app-stopped", kinds)
        self.assertIn("auto step-downs: 3, step-ups: 2", hci.render(r))


if __name__ == "__main__":
    unittest.main()
