#!/usr/bin/env python3
"""Checks that the documentation matches the code it describes.

    scripts/check-docs.py [path/to/pulse]      (default: .build/debug/pulse)

1. Commands. Every `pulse …` the living docs show (inline code and code blocks)
   must exist: each subcommand word, and each --option, is checked against the
   built CLI's own --help. Placeholders (<x>), brackets and a|b alternatives are
   understood. Release notes, the archive and the PLAN journal describe older
   versions and are not checked for commands.
2. Links. Every relative link and image in the Markdown files (smctl's notes
   aside) must point to a file that exists, and an #anchor to a heading of that
   file, slugged the way GitHub does.

Exits 1 and lists every problem, with its file and line.
"""
from __future__ import annotations

import re
import subprocess
import sys
import unicodedata
from functools import lru_cache
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
COMMAND_DOCS = ["README.md", "CONTRIBUTING.md", "docs/HELP.md", "docs/ARCHITECTURE.md", "docs/ROADMAP.md"]
LINK_EXCLUDED = ["docs/smctl/"]

problems: list[str] = []


def problem(path: Path, line: int, message: str) -> None:
    problems.append(f"{path.relative_to(ROOT)}:{line}: {message}")


# ---------------------------------------------------------------- commands


class CLI:
    def __init__(self, binary: Path):
        self.binary = binary

    @lru_cache(maxsize=None)
    def help(self, path: tuple[str, ...]) -> str | None:
        """The help of `pulse <path>`, or None when <path> is not a command."""
        result = subprocess.run([str(self.binary), *path, "--help"], capture_output=True, text=True)
        text = result.stdout + result.stderr
        usage = next((l for l in text.splitlines() if l.startswith("USAGE: ")), "")
        expected = "USAGE: pulse" + "".join(" " + word for word in path)
        if result.returncode != 0 or not (usage == expected or usage.startswith(expected + " ")):
            return None
        return text

    def has_subcommands(self, path: tuple[str, ...]) -> bool:
        return "\nSUBCOMMANDS:" in (self.help(path) or "")

    def options(self, path: tuple[str, ...]) -> set[str]:
        return set(re.findall(r"^\s+(?:-\w, )?(--[a-z0-9-]+)", self.help(path) or "", re.M)) | {"--help", "--version"}


WORD = re.compile(r"^[a-z][a-z0-9-]*$")


def expand(command: str) -> list[list[str]]:
    """'curve list|show [--json]' → [['curve', 'list', '--json'], ['curve', 'show', '--json']]."""
    text = command.replace("\\|", "|")
    text = re.sub(r"<[^>]*>", " ", text)          # placeholders: <rpm|%>, <curve>
    text = re.sub(r"[\[\]…]", " ", text)           # optional parts are still checked
    text = re.sub(r"\s*\|\s*", "|", text).strip("| ")
    variants: list[list[str]] = [[]]
    for token in text.split():
        choices = [c for c in token.split("|") if c]
        variants = [v + [c] for v in variants for c in choices] if choices else variants
    return variants


def check_command(cli: CLI, path: Path, line: int, command: str) -> None:
    for tokens in expand(command):
        position: tuple[str, ...] = ()
        words = [t for t in tokens if not t.startswith("-")]
        for word in words:
            if not cli.has_subcommands(position):
                break                               # the rest are arguments
            if WORD.match(word) and cli.help(position + (word,)) is not None:
                position += (word,)
                continue
            if WORD.match(word):
                where = "pulse" + "".join(" " + w for w in position)
                problem(path, line, f"`pulse {command}`: '{word}' is not a subcommand of '{where}'")
            break
        known = cli.options(position)
        for option in (t.split("=")[0] for t in tokens if t.startswith("--")):
            if option not in known:
                where = "pulse" + "".join(" " + w for w in position)
                problem(path, line, f"`pulse {command}`: '{where}' has no option {option}")


INVOCATION = re.compile(r"^(?:\$\s+)?(?:sudo\s+)?(?:\S*/)?pulse(?:\s+(.*))?$")


def commands_in(path: Path):
    """(line, arguments after 'pulse') for each pulse invocation in a Markdown file."""
    fence = None
    for number, raw in enumerate(path.read_text().splitlines(), 1):
        stripped = raw.strip()
        if stripped.startswith("```"):
            fence = None if fence is not None else stripped[3:].strip()
            continue
        if fence is not None:
            if fence in ("console", "") and not stripped.startswith("$ "):
                continue                            # program output
            if fence not in ("console", "sh", "bash", "shell", ""):
                continue
            candidates = [stripped]
        else:
            candidates = re.findall(r"`([^`]+)`", raw)
        for candidate in candidates:
            candidate = re.sub(r"\s+#.*$", "", candidate).strip()
            match = INVOCATION.match(candidate)
            if match:
                yield number, (match.group(1) or "").strip()


# ---------------------------------------------------------------- links


def slug(heading: str) -> str:
    """GitHub's anchor for a heading."""
    text = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", heading)        # links: their text
    text = re.sub(r"<[^>]+>", "", text).strip().lower()
    kept = "".join(c for c in text if c in " -" or unicodedata.category(c)[0] in "LMN" or unicodedata.category(c) == "Pc")
    return kept.replace(" ", "-")


@lru_cache(maxsize=None)
def anchors(path: Path) -> set[str]:
    found: set[str] = set()
    counts: dict[str, int] = {}
    fence = False
    for raw in path.read_text().splitlines():
        if raw.strip().startswith("```"):
            fence = not fence
            continue
        match = None if fence else re.match(r"^#{1,6}\s+(.*?)\s*#*\s*$", raw)
        if match:
            base = slug(match.group(1))
            n = counts.get(base, 0)
            counts[base] = n + 1
            found.add(base if n == 0 else f"{base}-{n}")
    return found


LINK = re.compile(r"!?\[[^\]]*\]\(([^)\s]+)(?:\s+\"[^\"]*\")?\)|(?:src|srcset|href)=\"([^\"]+)\"")


def check_links(path: Path) -> None:
    fence = False
    for number, raw in enumerate(path.read_text().splitlines(), 1):
        if raw.strip().startswith("```"):
            fence = not fence
            continue
        if fence:
            continue
        for match in LINK.finditer(re.sub(r"`[^`]*`", "", raw)):
            target = match.group(1) or match.group(2)
            if re.match(r"^[a-z][a-z0-9+.-]*:", target):
                continue                            # https:, mailto:
            file_part, _, anchor = target.partition("#")
            destination = (path.parent / file_part).resolve() if file_part else path
            if not destination.exists():
                problem(path, number, f"link to a missing file: {target}")
                continue
            if anchor and destination.suffix == ".md" and anchor not in anchors(destination):
                problem(path, number, f"link to a missing heading: {target}")


# ---------------------------------------------------------------- main


def main() -> int:
    binary = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / ".build/debug/pulse"
    if not binary.exists():
        print(f"{binary} not found: build it first (swift build --product pulse).", file=sys.stderr)
        return 2
    cli = CLI(binary)
    checked = 0
    for name in COMMAND_DOCS:
        for line, command in commands_in(ROOT / name):
            check_command(cli, ROOT / name, line, command)
            checked += 1
    tracked = subprocess.run(["git", "ls-files", "*.md"], cwd=ROOT, capture_output=True, text=True, check=True).stdout.split()
    documents = [ROOT / f for f in tracked if not any(f.startswith(e) for e in LINK_EXCLUDED)]
    for document in documents:
        check_links(document)
    for line in problems:
        print(line)
    print(f"{checked} commands in {len(COMMAND_DOCS)} files, links in {len(documents)} files: "
          + (f"{len(problems)} problem(s)." if problems else "OK."))
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
