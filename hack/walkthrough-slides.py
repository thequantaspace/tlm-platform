#!/usr/bin/env python3
"""Builds docs/walkthrough/tlm-walkthrough-slides.pdf from the recorded walkthrough.

We cut docs/walkthrough/tlm-walkthrough.cast at each "## N." heading that hack/walkthrough.sh prints, render
each part with agg (the same renderer and theme as the GIF) at a height that fits the whole part, and lay
each image out on a slide next to what we run, what we expect and what happened. Chrome prints the slides
to PDF. Rerun it after hack/record-walkthrough.sh, and update the numbers in SLIDES to match the new cast.

Needs python3 with Pillow, agg (on the PATH or in ~/.cargo/bin) and google-chrome.

Usage: hack/walkthrough-slides.py [cast] [pdf]
"""

import html
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unicodedata
from pathlib import Path

from PIL import Image

ROOT = Path(__file__).resolve().parent.parent
CAST = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "docs/walkthrough/tlm-walkthrough.cast"
PDF = Path(sys.argv[2]) if len(sys.argv) > 2 else ROOT / "docs/walkthrough/tlm-walkthrough-slides.pdf"
FONT_SIZE = 24  # rendered large, then scaled down on the slide, so the PDF stays sharp when zoomed

# One entry per slide, in walkthrough order. "step" is the walkthrough's step number; "split" cuts a step
# into two slides at the first output line that starts with that text.
SLIDES = [
    dict(step=1,
         run="<code>kubectl get serviceblueprints</code>, after a preflight check of the cluster and both TLM operators.",
         expect="Nexus has registered one ServiceBlueprint per service. That catalog is all TLM knows about the app.",
         got="8 blueprints. Seven are <code>optOut</code>, so every tenant gets them; <code>video-calls</code> is <code>optIn</code>."),
    dict(step=2,
         run="One <code>kubectl apply</code> with two Tenant resources: <code>nexus-free</code> on the free plan and <code>nexus-premium</code> on the subscription plan, each naming its admin.",
         expect="The validating webhook accepts both. This YAML is everything a platform user writes.",
         got="Both Tenants created."),
    dict(step=3,
         run="We watch both Tenants until they are Ready, then compare the <code>workspace</code> Deployment in each tenant namespace.",
         expect="TLM creates the namespace, certificates, Postgres and Redis, then every service in dependency order, then the routes. The plan sets the replica count.",
         got="Both Ready after 72 s. <code>workspace</code> runs 1/1 on free and 2/2 on subscription."),
    dict(step=4,
         run="Anonymous <code>curl</code> calls to <code>/channels</code> on each tenant's host, and to <code>/search</code> on the premium host.",
         expect="Each host reaches its own tenant's <code>workspace</code>, which refuses a call without a token. <code>/search</code> has no route yet.",
         got="HTTP 401 from <code>workspace</code> on both hosts. HTTP 404 for <code>/search</code>, answered by Envoy itself."),
    dict(step=5,
         run="The premium admin posts the setup token from the welcome email to <code>/setup</code>, then signs in at <code>/login</code>.",
         expect="TLM's onboarding hook created the admin and sent the welcome email to Mailpit. Setup activates the account and login returns a JWT.",
         got="<code>{\"state\":\"active\"}</code>, then HTTP 200 with a JWT. The setup link and password stay off screen."),
    dict(step=6,
         run="With the JWT we create a channel, open a WebSocket, post a message and read the channel back.",
         expect="<code>workspace</code>, <code>messaging</code> and <code>realtime-gateway</code> all answer on the same tenant host, each on its own paths.",
         got="Channel 201, message 201, read 200 with 1 message. The open socket received the message."),
    dict(step=7,
         run="The same premium JWT sent to <code>nexus-free</code>.",
         expect="Each tenant signs its tokens with its own key, so one tenant's token means nothing on another.",
         got="HTTP 401 from <code>nexus-free</code>'s <code>workspace</code>."),
    dict(step=8, split="$ kubectl apply",
         run="We show the <code>search</code> blueprint Nexus adds, without its comments.",
         expect="The blueprint names the resource kind to create, its dependencies, the plans it applies to, the values it takes from the tenant and plan, how to tell it is ready, and its path.",
         got="About 20 lines of YAML. TLM's code and configuration do not change."),
    dict(step=8, part=2,
         run="We apply the blueprint, watch <code>nexus-premium</code>, list its routes and search for the message from step 6.",
         expect="TLM adds <code>search</code> to every tenant it applies to, after <code>auth</code> and <code>messaging</code>, with its own route.",
         got="<code>nexus-premium</code> is Ready again after 3 s, a <code>search</code> route appears, and search returns the message."),
    dict(step=9,
         run="<code>kubectl delete tenants nexus-free nexus-premium</code>, then we watch until both are gone.",
         expect="TLM's cleanup finalizer removes the services, data stores, certificates and namespace before it lets each Tenant go.",
         got="Both Tenants and their namespaces are gone after 39 s."),
    dict(step=10,
         run="<code>kubectl delete</code> on the <code>search</code> blueprint, then we list the catalog.",
         expect="The catalog goes back to the 8 blueprints we started with.",
         got="Back to 8 blueprints. The walkthrough finished in 143 s."),
]

ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")


def width(line):
    return sum(2 if unicodedata.east_asian_width(c) in "WF" else 1 for c in ANSI.sub("", line))


def tool(name):
    found = shutil.which(name) or str(Path.home() / ".cargo/bin" / name)
    if not os.access(found, os.X_OK):
        sys.exit(f"walkthrough-slides: {name} not found")
    return found


def parts(cast):
    """Returns {step: (heading, raw output text)} and the cast's column count."""
    lines = cast.read_text().splitlines()
    cols = json.loads(lines[0])["term"]["cols"]
    out = "".join(e[2] for e in map(json.loads, lines[1:]) if e[1] == "o").replace("\r\n", "\n")
    heads = [m for m in re.finditer(r"^.*## (\d+)\. .*$", out, re.M)]
    steps = {}
    for i, m in enumerate(heads):
        start = 0 if i == 0 else m.start()
        end = heads[i + 1].start() if i + 1 < len(heads) else len(out)
        heading = re.sub(r"^.*?## \d+\.\s*", "", ANSI.sub("", m.group(0))).strip()
        steps[int(m.group(1))] = (heading, out[start:end].strip("\n"))
    return steps, cols


def render(agg, text, cols, png, work):
    cols = min(cols, max(width(line) for line in text.split("\n")) + 1)  # as wide as the step's longest line
    rows = sum(max(1, -(-width(line) // cols)) for line in text.split("\n")) + 1
    cast = work / (png.stem + ".cast")
    header = {"version": 3, "term": {"cols": cols, "rows": rows}}
    cast.write_text(json.dumps(header) + "\n" + json.dumps([0.1, "o", "\x1b[?25l" + text.replace("\n", "\r\n")]) + "\n")
    gif = work / (png.stem + ".gif")
    subprocess.run([agg, "--quiet", "--font-size", str(FONT_SIZE), "--theme", "asciinema",
                    "--last-frame-duration", "1", str(cast), str(gif)], check=True)
    with Image.open(gif) as im:
        im.seek(im.n_frames - 1)
        im.convert("RGB").save(png)


def slide_html(title, png, s):
    # Fit the image in the 770x570 box, but never draw the text larger than about 15 px.
    with Image.open(png) as im:
        w, h = im.size
    scale = min(770 / w, 570 / h, 15 / FONT_SIZE)
    rows = "".join(f'<div class="row"><h3>{h}</h3><p>{s[k]}</p></div>'
                   for h, k in (("What we run", "run"), ("What we expect", "expect"), ("What happened", "got")))
    return f"""<section class="slide">
  <header><h2>{html.escape(title)}</h2></header>
  <div class="body"><div class="shot"><img src="{png.as_uri()}" style="width:{w * scale:.0f}px"></div><div class="text">{rows}</div></div>
</section>"""


CSS = """
@page { size: 1280px 720px; margin: 0; }
* { box-sizing: border-box; }
body { margin: 0; font-family: "Inter", "Helvetica Neue", Arial, sans-serif; color: #1d2430; }
.slide { width: 1280px; height: 720px; padding: 36px 44px; page-break-after: always; display: flex;
         flex-direction: column; background: #f6f7f9; overflow: hidden; }
header { margin-bottom: 22px; }
header h2 { margin: 0; font-size: 27px; line-height: 1.2; font-weight: 650; }
.body { flex: 1; display: flex; gap: 32px; min-height: 0; }
.shot { flex: 0 1 auto; align-self: flex-start; background: #121314; border-radius: 10px; padding: 14px; }
.shot img { display: block; }
.text { flex: 1; display: flex; flex-direction: column; gap: 22px; }
.row h3 { margin: 0 0 6px; font-size: 13px; letter-spacing: .08em; text-transform: uppercase; color: #2f6fd6; }
.row p { margin: 0; font-size: 17px; line-height: 1.45; }
code { font-family: "DejaVu Sans Mono", monospace; font-size: .88em; background: #e6e9ef; padding: 1px 4px; border-radius: 3px; }
.cover { justify-content: center; padding: 80px; }
.cover h1 { font-size: 52px; margin: 0 0 16px; }
.cover p { font-size: 21px; line-height: 1.5; max-width: 980px; margin: 0 0 12px; color: #3a4352; }
"""

COVER = """<section class="slide cover">
  <h1>The TLM walkthrough, step by step</h1>
  <p>TLM turns one Tenant resource into an isolated tenant: its own namespace, certificates, data stores, app services and subdomain, all removed again when the Tenant is deleted.</p>
  <p>Each slide is one step of <code>hack/walkthrough.sh</code>, recorded on a kind cluster with Nexus as the app. The terminal output is from that recording; next to it we say what we run, what we expect and what happened.</p>
</section>"""


def main():
    agg, chrome = tool("agg"), tool("google-chrome")
    steps, cols = parts(CAST)
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        pages = [COVER]
        for i, s in enumerate(SLIDES, 1):
            title, text = steps[s["step"]]
            first, rest = text, ""
            for later in SLIDES:
                if later["step"] == s["step"] and "split" in later:
                    lines = text.split("\n")
                    cut = next(n for n, line in enumerate(lines) if ANSI.sub("", line).startswith(later["split"]))
                    first, rest = "\n".join(lines[:cut]), "\n".join(lines[cut:])
            body = rest if s.get("part") == 2 else first
            if s.get("part") == 2:
                title += " (continued)"
            png = work / f"slide-{i:02d}.png"
            render(agg, body, cols, png, work)
            pages.append(slide_html(f"Step {s['step']}: {title}", png, s))
        page = work / "slides.html"
        page.write_text(f"<!DOCTYPE html><html><head><meta charset='utf-8'><title>The TLM walkthrough, step by step</title><style>{CSS}</style></head><body>"
                        + "\n".join(pages) + "</body></html>")
        PDF.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run([chrome, "--headless", "--disable-gpu", "--no-pdf-header-footer", "--allow-file-access-from-files",
                        f"--print-to-pdf={PDF}", page.as_uri()], check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    print(f"wrote {PDF.relative_to(ROOT) if PDF.is_relative_to(ROOT) else PDF} ({len(SLIDES) + 1} pages)")


if __name__ == "__main__":
    main()
