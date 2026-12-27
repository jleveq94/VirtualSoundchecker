#!/usr/bin/env python3
"""Writes the GitHub title and notes for a release: release-notes.py v1.2.0 <notes file>. Prints the title.

Uses the version's own section of CHANGELOG.md, or else whatever is new under "Next", or else the commit messages.
"""
import re, subprocess, sys

NAME, REPO = "Virtual Soundchecker", "https://github.com/jleveq94/VirtualSoundchecker"


def git(*args):
    r = subprocess.run(["git", *args], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else ""


def sections(text):
    """{"1.0.0": (title, [lines])} for each "## 1.0.0: Title" heading."""
    found, lines = {}, None
    for line in text.splitlines():
        if m := re.match(r"## ([^:\s]+):?\s*(.*)", line):
            lines = []
            found[m[1]] = (m[2].strip(), lines)
        elif lines is not None and line.strip():
            lines.append(line.rstrip())
    return found


def notes(tag):
    version, previous = tag.removeprefix("v"), git("describe", "--tags", "--abbrev=0", "--match", "v*", f"{tag}^")
    try:
        log = sections(open("CHANGELOG.md", encoding="utf-8").read())
    except FileNotFoundError:
        log = {}
    title, lines = log.get(version, ("", []))
    if not lines:
        # "Next" may still hold lines that went out with the previous release.
        old = git("show", f"{previous}:CHANGELOG.md").splitlines() if previous else []
        title, lines = log.get("Next", ("", []))
        lines = [l for l in lines if l not in old]
        if not lines:
            title = ""
            subjects = git("log", "--no-merges", "--reverse", "--format=%s", f"{previous}..{tag}" if previous else tag)
            lines = [f"- {s.replace('[skip ci]', '').strip()}" for s in subjects.splitlines()] or ["- Maintenance release."]
    body = ["## What's new", "", *lines, "", "## Install", "",
            f"Download `VirtualSoundchecker-{version}.dmg`, open it and drag the app into Applications. It runs on Intel and Apple silicon Macs with macOS 13 or later.", "",
            "macOS blocks the app the first time: open **System Settings, Privacy & Security** and choose **Open Anyway**.", "",
            f"For Bitfocus Companion 4, import `VirtualSoundchecker-Companion-{version}.tgz` under **Modules, Import module package**."]
    if previous:
        body += ["", f"[All changes since {previous}]({REPO}/compare/{previous}...{tag})"]
    return f"{NAME} {version}" + (f": {title}" if title else ""), "\n".join(body) + "\n"


if __name__ == "__main__":
    heading, body = notes(sys.argv[1])
    open(sys.argv[2], "w", encoding="utf-8").write(body)
    print(heading)
