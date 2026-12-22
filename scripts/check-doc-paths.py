#!/usr/bin/env python3
"""Fails when AGENTS.md or ARCHITECTURE.md names a file or folder that is not in the repository.

Usage: scripts/check-doc-paths.py
A path is a word in `inline code` that has a slash or ends like a source file. It is written from the top of the
repository. What Git ignores may be missing: it is made on demand. Fenced code blocks are not read.
Python 3 standard library only.
"""
import os
import re
import subprocess
import sys

DOCUMENTS = ["AGENTS.md", "ARCHITECTURE.md"]
FILE_NAME = re.compile(r"\.(swift|m|h|c|sh|py|yml|md)$")


def git(*args):
    return subprocess.run(["git", *args], capture_output=True, text=True)


def named_paths(text):
    """(line number, path) for every path the text names."""
    for number, line in enumerate(text.split("\n"), 1):
        for code in re.findall(r"`([^`]+)`", line):
            words = code.split()
            for previous, word in zip([""] + words, words):
                if word.startswith(("-", "/", "~")) or "://" in word or previous == "--repo":
                    continue   # an option, a place outside the repository, or --repo's owner/name
                if "/" in word or FILE_NAME.search(word):
                    yield number, word


def main():
    os.chdir(git("rev-parse", "--show-toplevel").stdout.strip())
    listed = git("ls-files", "-z", "--cached", "--others", "--exclude-standard").stdout.split("\0")
    files = {f for f in listed if f and os.path.lexists(f)}   # Git's spelling, without files just moved away
    folders = {f[:i] for f in files for i, c in enumerate(f) if c == "/"}
    problems = 0
    for document in DOCUMENTS:
        if document not in files:
            print(f"{document} is missing")
            problems += 1
            continue
        with open(document, encoding="utf-8") as f:
            named = list(named_paths(f.read()))
        gone = [(number, path) for number, path in named
                if path.rstrip("/") not in files | folders and git("check-ignore", "-q", "--", path).returncode != 0]
        for number, path in gone:
            print(f"{document}:{number}: {path} is not in the repository")
        if not named:
            print(f"{document} names no paths, so there was nothing to check")
        problems += len(gone) + (not named)
        print(f"{document}: {len(named)} paths checked, {len(gone)} missing")
    if problems:
        print("Correct the document. Paths are written from the top of the repository.")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
