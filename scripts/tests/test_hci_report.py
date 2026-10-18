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
        self.assertEqual(len(r["retries"]), 1)
        self.assertAlmostEqual(r["first_retry_s"], 11.15, places=2)
        self.assertEqual((r["downs"], r["ups"]), (1, 1))
        self.assertEqual(r["other_device"], [])
        text = hci.render(r)
        self.assertIn("STATUS 559", text)
        self.assertIn("retries during our stream (AVDTP_Connect): 1", text)

    def testReportFlagsOtherDeviceAudio(self):
        r = run("other-device.log", "38:18:4c:aa:bb:cc")
        self.assertEqual(len(r["other_device"]), 1)
        self.assertEqual(r["other_device"][0].addr, "04:99:b9:11:22:33")
        self.assertIn("OTHER-DEVICE AUDIO", hci.render(r))

    def testOtherDeviceInferredAddress(self):
        r = run("other-device.log")
        self.assertEqual(r["addr"], "38:18:4c:aa:bb:cc")
        self.assertEqual(len(r["other_device"]), 1)

    def testCleanLogHasNoRetries(self):
        r = run("clean.log")
        self.assertEqual(len(r["retries"]), 0)
        self.assertIsNone(r["first_retry_s"])
        self.assertIn("none", hci.render(r))


if __name__ == "__main__":
    unittest.main()
