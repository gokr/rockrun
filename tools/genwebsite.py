#!/usr/bin/env python3
"""Generate the website release page from CHANGELOG.md and stamp the current
version onto the front page.

`website/releases.html` is derived, never hand-edited: it mirrors the
CHANGELOG (the same text that goes into the GitHub release notes) so the site
cannot drift from what actually shipped. `website/index.html` carries the
version in a `<strong id="version">` element and the same generator rewrites
it from `rockrun.nimble`.

The output is deterministic - the same CHANGELOG/nimble give the same bytes,
so the generated files can be committed and diffed.

Usage:
  python3 tools/genwebsite.py           # write website/releases.html + index.html
  python3 tools/genwebsite.py --check   # exit 1 if the site is out of date
"""

import html
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CHANGELOG = ROOT / "CHANGELOG.md"
NIMBLE = ROOT / "rockrun.nimble"
SITE = ROOT / "website"
RELEASES_HTML = SITE / "releases.html"
INDEX_HTML = SITE / "index.html"

ITCH = "https://gokra.itch.io/rockrun"
GITHUB = "https://github.com/gokr/rockrun"

SECTION_RE = re.compile(r"^## \[([^\]]+)\]\s*(?:-\s*(\S+))?\s*$")
SUBSECTION_RE = re.compile(r"^###\s+(.+?)\s*$")


def inline(text: str) -> str:
    """Render the small inline Markdown subset the CHANGELOG uses."""
    out = html.escape(text, quote=False)
    out = re.sub(r"`([^`]+)`", r"<code>\1</code>", out)
    out = re.sub(r"\*\*([^*]+)\*\*", r"<strong>\1</strong>", out)
    out = re.sub(r"(?<![\w*])\*([^*\n]+)\*(?![\w*])", r"<em>\1</em>", out)
    out = re.sub(r"\[([^\]]+)\]\(([^)\s]+)\)", r'<a href="\2">\1</a>', out)
    return out


def parse_changelog(text: str):
    """[(version, date, intro paragraphs, [(heading, [items])])], newest first.

    Only versioned sections are returned: `[Unreleased]` and the trailing
    link-reference block are skipped.
    """
    versions = []
    current = None
    block = None  # None = intro paragraphs, else list of items
    pending = []  # the item being collected across indented lines

    def flush_paragraph(lines):
        para = " ".join(line.strip() for line in lines if line.strip())
        return para

    for raw in text.splitlines():
        line = raw.rstrip()
        m = SECTION_RE.match(line)
        if m:
            if pending:
                block.append(flush_paragraph(pending))
                pending = []
            if current is not None:
                versions.append(current)
            name, date = m.group(1), m.group(2)
            if name.lower() == "unreleased":
                current = None
                continue
            current = (name, date, [], [])
            continue
        if current is None:
            continue
        sub = SUBSECTION_RE.match(line)
        if sub:
            if pending:
                block.append(flush_paragraph(pending))
                pending = []
            current[3].append((sub.group(1), []))
            block = current[3][-1][1]
            continue
        if line.startswith("- "):
            if pending:
                block.append(flush_paragraph(pending))
            pending = [line[2:]]
            continue
        if line.startswith("  ") and line.strip() and pending:
            # Continuation of the current bullet (the CHANGELOG wraps at 78).
            pending.append(line)
            continue
        # Blank line or anything else ends the current bullet/paragraph.
        if pending:
            if block is None:
                current[2].append(flush_paragraph(pending))
            else:
                block.append(flush_paragraph(pending))
            pending = []
        stripped = line.strip()
        if stripped and block is None:
            # Intro paragraph line (collected below).
            if not current[2] or current[2][-1].endswith((".", "!", "?")):
                current[2].append(stripped)
            else:
                current[2][-1] += " " + stripped

    if pending:
        if block is None:
            current[2].append(flush_paragraph(pending))
        else:
            block.append(flush_paragraph(pending))
    if current is not None:
        versions.append(current)
    return versions


def anchor(version: str) -> str:
    """HTML id for a version: 1.4.0 -> v1-4-0."""
    return "v" + re.sub(r"[^0-9A-Za-z]+", "-", version).strip("-")


def render_release(version, date, intro, blocks, latest, prev_version):
    out = []
    ident = anchor(version)
    badge = ' <span class="badge">Latest</span>' if latest else ""
    out.append(f'<article class="release" id="{ident}">')
    out.append('<header class="releasehead">')
    out.append(f'<h2>{html.escape(version)}{badge}</h2>')
    if date:
        out.append(f'<time datetime="{html.escape(date)}">{html.escape(date)}</time>')
    links = [
        f'<a href="{GITHUB}/releases/tag/v{version}">GitHub release ↗</a>'
    ]
    if prev_version:
        links.append(
            f'<a href="{GITHUB}/compare/v{prev_version}...v{version}">Diff ↗</a>'
        )
    out.append('<p class="links">' + " · ".join(links) + "</p>")
    out.append("</header>")
    for para in intro:
        out.append(f"<p>{inline(para)}</p>")
    for heading, items in blocks:
        out.append(f"<h3>{html.escape(heading)}</h3>")
        out.append("<ul>")
        for item in items:
            out.append(f"<li>{inline(item)}</li>")
        out.append("</ul>")
    out.append("</article>")
    return "\n".join(out)


def render_releases_page(versions) -> str:
    latest = versions[0]
    chips = []
    for i, (version, date, _intro, _blocks) in enumerate(versions):
        active = ' class="active"' if i == 0 else ""
        chips.append(f'<a{active} href="#{anchor(version)}">{html.escape(version)}</a>')

    articles = []
    for i, (version, date, intro, blocks) in enumerate(versions):
        prev_version = versions[i + 1][0] if i + 1 < len(versions) else None
        articles.append(
            render_release(version, date, intro, blocks, i == 0, prev_version)
        )

    return f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Rockrun — Release notes</title>
<link rel="icon" href="assets/jewel.png">
<link rel="stylesheet" href="rockrun.css">
</head>
<body id="top">
<header><a class="brand" href="index.html"><img src="assets/jewel.png" alt="">Rockrun</a>
<nav><a href="index.html#game">The game</a><a href="index.html#crew">The crew</a><a href="index.html#controls">Controls</a><a class="here" href="releases.html">Releases</a></nav>
<a class="version" href="#{anchor(latest[0])}">v{html.escape(latest[0])}</a></header>
<main class="releases">
<section class="releaselead">
<h1>Release <span>notes</span></h1>
<p>Everything that has shipped in Rockrun, newest first — the same text as
<a href="{GITHUB}/blob/main/CHANGELOG.md">CHANGELOG.md</a> in the repository.
The current version is <strong>v{html.escape(latest[0])}</strong>{f" ({latest[1]})" if latest[1] else ""}.</p>
<div class="actions"><a class="cta" href="{ITCH}">Download v{html.escape(latest[0])}</a><a class="cta" href="{GITHUB}">GitHub</a></div>
<nav class="versions">{' '.join(chips)}</nav>
</section>
{chr(10).join(articles)}
</main>
<footer>Rockrun by Göran Krampe · This page is generated from <a href="{GITHUB}/blob/main/CHANGELOG.md">CHANGELOG.md</a> by <code>tools/genwebsite.py</code> · Music: <a href="https://incompetech.com">Kevin MacLeod</a> (<a href="https://creativecommons.org/licenses/by/4.0/">CC BY 4.0</a>)</footer>
</body>
</html>
"""


def read_version() -> str:
    m = re.search(r'^version\s*=\s*"([^"]+)"', NIMBLE.read_text(), re.M)
    if not m:
        sys.exit("cannot read version from rockrun.nimble")
    return m.group(1)


def stamp_index(text: str, version: str) -> str:
    """Put the current version into index.html's `<strong id="version">`.

    Only the text inside the element is replaced (not the whole match), so
    running the generator twice is a no-op.
    """
    label = f"v{version}"

    def swap(m):
        return m.group(1) + label + m.group(2)

    new, count = re.subn(r'(<strong id="version">)[^<]*(</strong>)', swap, text)
    if count != 1:
        sys.exit(
            f'website/index.html must contain exactly one <strong id="version"> '
            f"element (found {count})"
        )
    return new


def main() -> int:
    check = "--check" in sys.argv[1:]
    version = read_version()
    releases = render_releases_page(parse_changelog(CHANGELOG.read_text()))
    index = stamp_index(INDEX_HTML.read_text(), version)

    targets = {RELEASES_HTML: releases, INDEX_HTML: index}
    if check:
        stale = [p for p, body in targets.items() if not p.exists() or p.read_text() != body]
        for path in stale:
            print(f"out of date: {path.relative_to(ROOT)}")
        if stale:
            print("run: python3 tools/genwebsite.py")
            return 1
        print("website is up to date")
        return 0

    for path, body in targets.items():
        path.write_text(body)
        print(f"wrote {path.relative_to(ROOT)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
