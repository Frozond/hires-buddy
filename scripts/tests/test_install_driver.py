import os
import plistlib
import shutil
import subprocess
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(os.path.dirname(os.path.dirname(HERE)), "driver", "install.sh")
SYSTEM_FOLDER = "/Library/Audio/Plug-Ins/HAL"


class InstallDriverTests(unittest.TestCase):
    """driver/install.sh on a temporary folder instead of the system's. The commands that need root (and the audio
    restart) are stand-ins; copying, moving and checking signatures are real."""

    def setUp(self):
        self.folder = os.path.realpath(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.folder)
        self.system = os.path.join(self.folder, "HAL")
        self.commands = os.path.join(self.folder, "commands")
        self.restarts = os.path.join(self.folder, "restarts")
        os.makedirs(self.system)
        os.makedirs(self.commands)
        self.command("id", "echo 0")
        self.command("chown", "exit 0")
        self.command("killall", f'echo "$@" >> "{self.restarts}"')

        self.script = os.path.join(self.folder, "driver", "install.sh")
        self.built = os.path.join(self.folder, "driver", "build", "HiResBuddy.driver")
        self.installed = os.path.join(self.system, "HiResBuddy.driver")
        self.driver(self.built, "new")
        with open(SCRIPT, encoding="utf-8") as f:
            text = f.read()
        self.assertIn(SYSTEM_FOLDER, text)
        with open(self.script, "w", encoding="utf-8") as f:
            f.write(text.replace(SYSTEM_FOLDER, self.system))

    def command(self, name, body):
        path = os.path.join(self.commands, name)
        with open(path, "w", encoding="utf-8") as f:
            f.write(f"#!/bin/sh\n{body}\n")
        os.chmod(path, 0o755)

    def driver(self, path, version):
        """A signed bundle built like the real driver; `version` tells one from another."""
        os.makedirs(os.path.join(path, "Contents", "MacOS"))
        os.makedirs(os.path.join(path, "Contents", "Resources"))
        shutil.copyfile("/usr/bin/true", self.binary(path))
        os.chmod(self.binary(path), 0o755)
        with open(os.path.join(path, "Contents", "Info.plist"), "wb") as f:
            plistlib.dump({"CFBundleExecutable": "BlackHole", "CFBundleIdentifier": "dev.hiresbuddy.driver",
                           "CFBundlePackageType": "BNDL"}, f)
        with open(os.path.join(path, "Contents", "Resources", "VERSION"), "w", encoding="utf-8") as f:
            f.write(version)
        subprocess.run(["codesign", "--force", "--sign", "-", path], check=True, capture_output=True)

    def binary(self, path):
        return os.path.join(path, "Contents", "MacOS", "BlackHole")

    def requirement(self, path):
        """What `path`'s signature asks of a copy of it, as codesign prints it."""
        printed = subprocess.run(["codesign", "-d", "-r-", path], check=True, capture_output=True, text=True).stdout
        return printed.split("designated => ")[1].strip()

    def install(self, *args):
        return subprocess.run(["/bin/sh", self.script, *args], capture_output=True, text=True,
                              env={"PATH": f"{self.commands}:/usr/bin:/bin"})

    def assertInstalled(self, version, result):
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertOnlyDriverIs(version)
        with open(self.restarts, encoding="utf-8") as f:
            self.assertEqual(f.read(), "-9 coreaudiod\n")

    def assertRefused(self, result, keeping):
        self.assertNotEqual(result.returncode, 0)
        self.assertNotEqual(result.stderr, "")
        self.assertOnlyDriverIs(keeping)
        self.assertFalse(os.path.exists(self.restarts), "sound was interrupted for nothing")

    def assertOnlyDriverIs(self, version):
        self.assertEqual(os.listdir(self.system), ["HiResBuddy.driver"])
        with open(os.path.join(self.installed, "Contents", "Resources", "VERSION"), encoding="utf-8") as f:
            self.assertEqual(f.read(), version)
        subprocess.run(["codesign", "--verify", "--strict", self.installed], check=True, capture_output=True)

    def testInstallsWhereThereIsNoDriver(self):
        self.assertInstalled("new", self.install())

    def testReplacesTheOldDriver(self):
        self.driver(self.installed, "old")
        self.assertInstalled("new", self.install())

    def testInstallsTheDriverItIsGiven(self):
        other = os.path.join(self.folder, "it's elsewhere", "HiResBuddy.driver")
        self.driver(other, "given")
        self.assertInstalled("given", self.install(other, self.requirement(other)))

    def testACopyThatFailsKeepsTheOldDriver(self):
        self.driver(self.installed, "old")
        os.chmod(self.binary(self.built), 0)   # cp cannot read it
        self.assertRefused(self.install(), keeping="old")

    def testADamagedDriverIsRefused(self):
        self.driver(self.installed, "old")
        with open(os.path.join(self.built, "Contents", "Resources", "VERSION"), "a", encoding="utf-8") as f:
            f.write("damaged")
        self.assertRefused(self.install(), keeping="old")

    def testAnotherDriverThanTheExpectedOneIsRefused(self):
        self.driver(self.installed, "old")
        expected = self.requirement(self.built)
        shutil.rmtree(self.built)
        self.driver(self.built, "swapped")   # its own signature is fine
        self.assertRefused(self.install(self.built, expected), keeping="old")

    def testALinkToTheExpectedDriverIsRefused(self):
        # What a link leads to can change after the check.
        self.driver(self.installed, "old")
        link = os.path.join(self.folder, "link.driver")
        os.symlink(self.built, link)
        self.assertRefused(self.install(link, self.requirement(self.built)), keeping="old")

    def testTheOldDriverGoesBackWhenTheNewOneCannotTakeItsPlace(self):
        self.driver(self.installed, "old")
        # Only the first move to the driver's place fails.
        self.command("mv", f"""if [ "$2" = "{self.installed}" ] && [ ! -e "$0.failed" ]; then
    touch "$0.failed"; echo "mv: no" >&2; exit 1
fi
exec /bin/mv "$@" """)
        self.assertRefused(self.install(), keeping="old")


if __name__ == "__main__":
    unittest.main()
