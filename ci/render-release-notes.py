#!/usr/bin/env python3
"""Render the GitHub Release body from the checked-in template.

The template keeps the download table and badges in one place. A hand-written
``docs/releases/<tag>.md`` still owns the prose: its body (everything after the
title line) is injected where ``__RELEASE_NOTES__`` sits, so maintainers keep
writing the release narrative in Markdown while the asset table stays in sync
with the workflow.

Usage:
    python3 ci/render-release-notes.py \
        --repository chuxuehaocai/Lazer \
        --tag v2.1.100 \
        --sha <commit> \
        --version 2.1.100 \
        --flutter 3.47.0 \
        --output release_body.md
"""

from __future__ import annotations

import argparse
import subprocess
import sys
from pathlib import Path

TEMPLATE = Path(".github/release_template.md")


def read_release_notes(tag: str) -> str:
    """Returns the hand-written notes body for ``tag``, or '' when absent."""
    path = Path("docs/releases") / f"{tag}.md"
    if not path.is_file():
        return ""
    lines = path.read_text(encoding="utf-8").splitlines()
    # Drop the leading "# Lazer vX" title: the Release itself already carries
    # the tag as its title.
    while lines and not lines[0].strip():
        lines.pop(0)
    if lines and lines[0].lstrip().startswith("# "):
        lines.pop(0)
    # Older notes carry their own Downloads table and download-count badge.
    # The template owns both now, so stop at the first download heading and
    # avoid shipping the table twice.
    kept: list[str] = []
    for line in lines:
        if line.startswith("#") and "ownload" in line:
            break
        kept.append(line)
    return "\n".join(kept).strip()


def commit_log(previous_tag: str | None, sha: str) -> str:
    """Lists commits since the previous tag, newest first, as Markdown bullets."""
    revision = f"{previous_tag}..{sha}" if previous_tag else sha
    try:
        result = subprocess.run(
            ["git", "log", "--no-merges", "--pretty=format:- %s (%h)", revision],
            capture_output=True,
            text=True,
            check=True,
        )
    except (OSError, subprocess.CalledProcessError):
        return ""
    return result.stdout.strip()


def previous_tag(tag: str) -> str | None:
    """The newest version tag that sorts before ``tag``."""
    try:
        result = subprocess.run(
            ["git", "tag", "--sort=-v:refname"],
            capture_output=True,
            text=True,
            check=True,
        )
    except (OSError, subprocess.CalledProcessError):
        return None
    for candidate in result.stdout.split():
        if candidate != tag:
            return candidate
    return None


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repository", required=True, help="owner/name")
    parser.add_argument("--tag", required=True, help="release tag, e.g. v2.1.100")
    parser.add_argument("--sha", required=True, help="commit the build was cut from")
    parser.add_argument("--version", required=True, help="version without the v prefix")
    parser.add_argument("--flutter", default="", help="Flutter SDK version")
    parser.add_argument("--previous-tag", default=None, help="tag to diff the log against")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()

    if not TEMPLATE.is_file():
        print(f"Missing release template: {TEMPLATE}", file=sys.stderr)
        return 1

    tag = args.tag if args.tag.startswith("v") else f"v{args.tag}"
    base_url = f"https://github.com/{args.repository}/releases/download/{tag}"

    notes = read_release_notes(tag)
    if not notes:
        notes = "### Highlights\n\n- See the commit log below."

    build_info_lines = ["- Commit: `{}`".format(args.sha)]
    if args.flutter:
        build_info_lines.append(f"- Flutter: `{args.flutter}`")
    build_info = "\n".join(build_info_lines)

    log = commit_log(args.previous_tag or previous_tag(tag), args.sha) or "- Manual build"

    rendered = (
        TEMPLATE.read_text(encoding="utf-8")
        .replace("__REPO__", args.repository)
        .replace("__TAG__", tag)
        .replace("__VERSION__", args.version)
        .replace("__BASE_URL__", base_url)
        .replace("__RELEASE_NOTES__", notes)
        .replace("__BUILD_INFO__", build_info)
        .replace("__COMMIT_LOG__", log)
    )
    args.output.write_text(rendered, encoding="utf-8")
    print(f"Rendered release notes for {tag} -> {args.output}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
