import os
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(os.path.dirname(HERE), "check-doc-paths.py")


class CheckDocPathsTests(unittest.TestCase):
    """The script, run in a small Git repository with its own AGENTS.md and ARCHITECTURE.md."""

    def setUp(self):
        self.repo = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.repo)
        # HOME: the user's own Git settings and ignore rules stay out of it.
        self.env = {"PATH": os.environ["PATH"], "HOME": self.repo, "GIT_CONFIG_NOSYSTEM": "1"}
        self.write("Sources/App/Main.swift")
        self.write("scripts/build.sh")
        self.write(".gitignore", "/build/\n/.scratch/\n")
        self.write("AGENTS.md", "Build with `scripts/build.sh`.\n")
        self.write("ARCHITECTURE.md", "The app starts in `Sources/App/Main.swift`.\n")
        self.git("init", "-q")
        self.git("add", ".")

    def write(self, path, text=""):
        path = os.path.join(self.repo, path)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)

    def git(self, *args):
        subprocess.run(["git", *args], cwd=self.repo, env=self.env, check=True)

    def check(self, folder="."):
        return subprocess.run([sys.executable, "-I", SCRIPT], cwd=os.path.join(self.repo, folder), env=self.env,
                              capture_output=True, text=True)

    def assertPasses(self, result):
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def assertFails(self, result, *reported):
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        for text in reported:
            self.assertIn(text, result.stdout)

    def testPassesWhenEveryNamedPathExists(self):
        self.write("AGENTS.md", "Run `scripts/build.sh release`. The code is in `Sources/` and `Sources/App`.\n")
        self.assertPasses(self.check())

    def testReportsAMissingFileWithItsLine(self):
        self.write("AGENTS.md", "# App\n\nBuild with `scripts/bulid.sh`.\n")
        self.assertFails(self.check(), "AGENTS.md:3", "scripts/bulid.sh")

    def testReportsAMissingFolder(self):
        self.write("AGENTS.md", "The code is in `Source/`.\n")
        self.assertFails(self.check(), "Source/")

    def testReportsAMissingFileNamedWithoutAFolder(self):
        self.write("AGENTS.md", "Words are in `GLOSSARY.md`.\n")
        self.assertFails(self.check(), "GLOSSARY.md")

    def testReadsTheMapToo(self):
        self.write("ARCHITECTURE.md", "The app starts in `Sources/App/Start.swift`.\n")
        self.assertFails(self.check(), "ARCHITECTURE.md:1", "Sources/App/Start.swift")

    def testReportsAPathThatDiffersOnlyInCase(self):
        # macOS opens it anyway; Linux and GitHub do not.
        self.write("AGENTS.md", "The app starts in `sources/App/Main.swift`.\n")
        self.assertFails(self.check(), "sources/App/Main.swift")

    def testReportsAFileMovedWithoutTellingGit(self):
        os.rename(os.path.join(self.repo, "scripts/build.sh"), os.path.join(self.repo, "scripts/make.sh"))
        self.assertFails(self.check(), "scripts/build.sh")

    def testCountsANewFileBeforeItIsAdded(self):
        self.write("scripts/release.sh")
        self.write("AGENTS.md", "Release with `scripts/release.sh`.\n")
        self.assertPasses(self.check())

    def testAllowsWhatGitIgnores(self):
        # Made on demand, so a fresh checkout does not have it.
        self.write("AGENTS.md", "`scripts/build.sh` writes `build/App.app`. Throwaway files go in `.scratch/`.\n")
        self.assertPasses(self.check())

    def testAllowsASubmoduleThatIsNotFetched(self):
        # CI checks out without submodules: the folder is there, but empty.
        self.git("update-index", "--add", "--cacheinfo", "160000," + "1" * 40 + ",driver/Fork")
        os.makedirs(os.path.join(self.repo, "driver/Fork"))
        self.write("AGENTS.md", "Leave `driver/Fork/` alone.\n")
        self.assertPasses(self.check())

    def testSkipsWordsThatAreNotPathsInTheRepository(self):
        for words in ["gh pr create --repo owner/name", "swift build --scratch-path=/tmp/x", "StreamStats.codec",
                      "https://example.com/guide.md", "~/Library/Logs", "/Library/Audio/Plug-Ins"]:
            with self.subTest(words):
                self.write("AGENTS.md", "Build with `scripts/build.sh`, then `%s`.\n" % words)
                self.assertPasses(self.check())

    def testWorksFromASubfolder(self):
        self.assertPasses(self.check(folder="scripts"))

    def testFailsWhenADocumentNamesNoPaths(self):
        # Finding nothing to check must not look like a pass.
        self.write("ARCHITECTURE.md", "Nothing to see here.\n")
        self.assertFails(self.check(), "ARCHITECTURE.md")

    def testFailsWhenADocumentIsMissing(self):
        os.remove(os.path.join(self.repo, "ARCHITECTURE.md"))
        self.assertFails(self.check(), "ARCHITECTURE.md")


if __name__ == "__main__":
    unittest.main()
