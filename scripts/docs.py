#!/usr/bin/env python3
"""Build a static handbook with the Python standard library. No network or browser dependency."""
from pathlib import Path
import argparse
import html
import json
import sys

ROOT = Path(__file__).resolve().parents[1]
DOCS = ROOT / "docs"
SOURCE = DOCS / "source"
PAGES = ("capabilities", "decisions", "history", "backlog")
STYLE = """
:root{color-scheme:light dark;font:16px/1.6 system-ui,sans-serif;--accent:light-dark(#275d58,#89cbbd);--rule:light-dark(#ced6d2,#3b4744)}
*{box-sizing:border-box}body{max-width:65rem;margin:auto;padding:2rem;color:light-dark(#202c29,#e7efec);background:light-dark(#f9faf7,#18221f)}
header{border-bottom:1px solid var(--rule);padding-bottom:1rem}nav{display:flex;gap:1.2rem;flex-wrap:wrap}a{color:var(--accent);text-underline-offset:.18em}
main{max-width:52rem}h1{font-size:clamp(2rem,4vw,3rem);line-height:1.1;margin:2.5rem 0 1rem}article{padding:1.25rem 0;border-bottom:1px solid var(--rule)}
h2{font-size:1.25rem;margin:.5rem 0}p{margin:.5rem 0}.meta{font-size:.85rem;color:var(--accent)}code{overflow-wrap:anywhere}footer{margin-top:2rem}
"""
def esc(raw):
    return html.escape(str(raw), quote=True)

def layout(title, body):
    links = " ".join(f'<a href="{name}.html">{name.capitalize()}</a>' for name in PAGES)
    return (f'<!doctype html>\n<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">'
            f'<title>{esc(title)} · Daymail</title><style>{STYLE}</style></head><body><header><nav aria-label="Handbook">'
            f'<a href="index.html">Daymail handbook</a>{links}</nav></header><main><h1>{esc(title)}</h1>{body}</main></body></html>\n')

def build(check):
    generated = {}
    seen = set()
    for name in PAGES:
        source = json.loads((SOURCE / f"{name}.json").read_text())
        sections = []
        for record in source["entries"]:
            key = record["id"]
            if key in seen:
                raise ValueError(f"Duplicate record {key}")
            seen.add(key)
            body = "".join(f"<p>{esc(text)}</p>" for text in record["body"])
            refs = []
            for path in record.get("files", []):
                if not (ROOT / path).exists():
                    raise ValueError(f"Missing referenced file {path}")
                refs.append(f'<a href="../{esc(path)}"><code>{esc(path)}</code></a>')
            sections.append(f'<article id="{esc(key)}"><div class="meta">{esc(key)} · {esc(record["status"])}</div>'
                            f'<h2>{esc(record["title"])}</h2>{body}<p>{" · ".join(refs)}</p></article>')
        generated[name] = layout(source["title"], f'<p>{esc(source["intro"])}</p>' + "".join(sections))
    generated["index"] = layout("Daymail handbook", "<p>Daymail organizes personal mail on the Mac. Start with Needs Attention, check uncertain decisions in Review, and use All Mail to search your folders.</p>" +
        '<article><h2><a href="capabilities.html">What works today</a></h2><p>Behavior, implementation, portability contracts, and verification for each feature.</p></article>'+
        '<article><h2><a href="history.html">Product history</a></h2><p>What changed, when, and how the work was checked.</p></article>'+
        '<article><h2><a href="decisions.html">Design decisions</a></h2><p>Why mail state, local inference, cloud escalation, and automation work this way.</p></article>'+
        '<article><h2><a href="backlog.html">Work ahead</a></h2><p>Release evidence and future improvements, with acceptance criteria.</p></article>')
    for key, data in generated.items():
        dest = DOCS / f"{key}.html"
        if check:
            if not dest.exists() or dest.read_text() != data:
                raise ValueError(f"Regenerate {dest.name}")
        else:
            dest.write_text(data)
    print(f"{len(generated)} handbook pages, {len(seen)} linked records")

if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--check", action="store_true")
    try:
        build(parser.parse_args().check)
    except ValueError as err:
        sys.exit(str(err))
