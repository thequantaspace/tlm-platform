#!/usr/bin/env python3
"""Builds docs/walkthrough/tlm-walkthrough-slides.pdf, the tenant onboarding story told with the recorded walkthrough.

We cut docs/walkthrough/tlm-walkthrough.cast at each "## N." heading that hack/walkthrough.sh prints, render
each part with agg (the same renderer and theme as the GIF) at a height that fits the whole part, and place
each image on a slide with the story of that phase. Each slide picks the layout that shows its terminal output
largest: output on top with three notes below it, or output on the left with the notes beside it. Chrome
prints the slides to PDF. The colours follow the CNCF brand palette.

Rerun it after hack/record-walkthrough.sh, and update the numbers in PHASES to match the new cast.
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
FONT_SIZE = 24  # agg renders large; the slide scales it down, so the PDF stays sharp when zoomed
MAX_TEXT_PX = 15  # the terminal text on a slide is never drawn larger than this

# One entry per slide, in walkthrough order. "step" is the walkthrough step it shows. "split" cuts that step
# into two slides at the first output line starting with that text; "part": 2 takes the second half.
# Every statement here is about what the operators and Nexus do; docs/architecture.md has the detail.
PHASES = [
    dict(step=1, name="Register",
         headline="The app registers its services with TLM",
         story="Before any tenant exists, Nexus describes each of its services as a ServiceBlueprint. "
               "This cluster-wide catalog is all TLM knows about the app.",
         notes=[("ServiceBlueprint", "One per service. It names the resource to create in each tenant, the plans "
                 "that get it, what it depends on, and the URL paths it serves."),
                ("KIND", "The custom resource TLM creates in each tenant namespace, such as <code>AuthService</code>. "
                 "The app's Helm operator for that kind installs the service."),
                ("DEFAULT: optOut / optIn", "<code>optOut</code> services run for every eligible tenant unless it "
                 "turns them off. <code>optIn</code> services, here <code>video-calls</code>, run only for tenants "
                 "that turn them on.")]),
    dict(step=2, name="Declare",
         headline="A new customer is one Tenant resource",
         story="We declare two customers in one YAML: nexus-free on the free plan and nexus-premium on the "
               "subscription plan. TLM's validating webhook checks each Tenant against the catalog before it is stored.",
         notes=[("subdomain", "Where the tenant is served: <code>nexus-free</code> becomes "
                 "<code>https://nexus-free.&lt;root domain&gt;</code>. It must be unique and can't change later."),
                ("plan", "<code>free</code> or <code>subscription</code>. It sets the replicas, autoscaling, "
                 "disruption budgets, Postgres instances, Redis replicas and the namespace quota."),
                ("admin", "The customer's first administrator. TLM creates this account in the app once the "
                 "tenant is Ready. After that, it can't change.")]),
    dict(step=3, name="Provision",
         headline="TLM builds each tenant from the catalog",
         story="The tenant operator reconciles each Tenant until every service in the catalog that applies to "
               "it is running. Both tenants went from Provisioning to Ready in 72 seconds.",
         notes=[("Namespace and prerequisites", "<code>tenant-&lt;name&gt;</code> with a quota, default-deny "
                 "network policies, and a service account and TLS certificate for each service."),
                ("Services in dependency order", "One resource per blueprint that applies. Postgres and Redis "
                 "start first; a service starts only when everything it depends on is ready."),
                ("The plan at work", "The same <code>workspace</code> blueprint runs 1 replica for nexus-free "
                 "and 2 for nexus-premium, because each plan has its own values.")]),
    dict(step=4, name="Route",
         headline="Each tenant gets its own front door",
         story="TLM adds an HTTPRoute on the shared Envoy gateway for every routed service, under the tenant's "
               "own host. Envoy reaches each service over mutual TLS.",
         notes=[("One host per tenant", "nexus-free and nexus-premium answer on their own subdomains, behind "
                 "the gateway's wildcard certificate."),
                ("Each service owns its paths", "<code>/channels</code> goes to <code>workspace</code>, which names "
                 "itself in <code>x-nexus-service</code> and refuses a call without a token (401)."),
                ("No blueprint, no route", "<code>/search</code> gets a 404 from Envoy itself. No search blueprint "
                 "is registered yet, so no tenant has a route for it.")]),
    dict(step=5, name="Invite",
         headline="The first admin is invited automatically",
         story="Once a tenant is Ready, TLM's onboarding controller calls hooks that the app declares on its "
               "blueprints, over mutual TLS, one step at a time.",
         notes=[("Create the admin", "The <code>auth</code> service creates the admin from "
                 "<code>spec.admin</code> as a pending account and returns a single-use setup token."),
                ("Send the invitation", "The <code>notification</code> service emails the setup link. Here "
                 "Mailpit catches the email; no mail leaves the cluster."),
                ("Activate", "The admin sets a password through the link and signs in for a JWT. TLM polls "
                 "<code>auth</code> until the account reports active.")]),
    dict(step=6, name="Use",
         headline="From here on, it is just the app",
         story="The premium admin creates a channel, opens a live socket and posts a message. Three services "
               "answer on the same tenant host, each on its own paths.",
         notes=[("workspace", "Creates the channel <code>launch</code> and returns HTTP 201."),
                ("messaging", "Stores the message (201) and returns it when the channel is read (200)."),
                ("realtime-gateway", "Messaging hands the new message to realtime-gateway, which fans it out "
                 "through Redis to every open socket of the tenant.")]),
    dict(step=7, name="Observe",
         headline="Every request leaves a trace",
         story="Envoy starts a trace for every request, and each Nexus service adds its own span. The spans go "
               "through the platform's OpenTelemetry Collector to Tempo, where we read the message's trace back.",
         notes=[("tlm-gateway", "Envoy's spans: the request arriving at the gateway, and the route of this "
                 "tenant's <code>messaging</code> service forwarding it."),
                ("messaging", "The service's span, tagged with the tenant. Inside it, messaging asks "
                 "<code>workspace</code> whether the channel exists and hands the message to "
                 "<code>realtime-gateway</code>."),
                ("One collector for all tenants", "Each tenant namespace has an <code>otel-collector</code> name "
                 "that points at the platform's collector, which strips query strings before Tempo stores a "
                 "trace.")]),
    dict(step=7, image="docs/walkthrough/grafana-trace.png", name="Observe",
         headline="The same trace in Grafana",
         story="Grafana reads Tempo, so the trace ID printed in the terminal opens the same request as a "
               "timeline.",
         notes=[("A timeline of spans", "Each bar is a span. A nested bar is a call the service made while "
                 "it handled the request."),
                ("Tenant on every span", "The messaging span carries the tenant, the route and the status code, "
                 "so one tenant's requests can be told from another's."),
                ("Metrics in the same place", "Prometheus scrapes every service's <code>/metrics</code>, and "
                 "Grafana also holds TLM's onboarding and deletion dashboards.")]),
    dict(step=8, name="Isolate",
         headline="Tenants share a cluster, not data",
         story="We send the premium admin's token to nexus-free. It is refused, because nothing about one "
               "tenant is valid in another.",
         notes=[("Separate signing keys", "TLM generates a random JWT key per tenant. Each tenant's services "
                 "accept only tokens signed with their own tenant's key."),
                ("Separate networks", "Each tenant namespace denies traffic by default. Its policies admit "
                 "Envoy, Prometheus, the namespace itself and TLM's onboarding calls, never another tenant."),
                ("Separate data", "Each tenant runs its own Postgres and Redis in its own namespace.")]),
    dict(step=9, split="$ kubectl apply", name="Extend",
         headline="The app grows without touching TLM",
         story="Nexus adds a search service. To offer it to tenants, it registers one more blueprint. TLM's "
               "code and configuration do not change.",
         notes=[("target and dependsOn", "Create a <code>SearchService</code> in each tenant, once "
                 "<code>auth</code> and <code>messaging</code> are ready."),
                ("eligibility and default", "Both plans get it, and <code>optOut</code> means every eligible "
                 "tenant runs it unless it turns it off."),
                ("valueMapping, readiness, ingress", "Which tenant and plan values fill the service's settings, "
                 "which condition means it is ready, and the path it serves.")]),
    dict(step=9, part=2, name="Extend",
         headline="Every tenant picks up the new service",
         story="Applying the blueprint is the whole rollout. The tenant operator watches the catalog, starts "
               "watching the new kind at run time, and reconciles every Tenant.",
         notes=[("Provisioning, then Ready", "nexus-premium goes back to Provisioning while search starts, and "
                 "is Ready again 3 seconds later."),
                ("A new route", "<code>search</code> joins the tenant's HTTPRoutes, next to the services it "
                 "already had."),
                ("End to end", "Searching for <code>hello</code> finds the message posted earlier, answered by the "
                 "new search service.")]),
    dict(step=10, name="Offboard",
         headline="Removing a customer is one command",
         story="We delete both Tenants. TLM's cleanup finalizer keeps each one visible as Deleting until "
               "everything TLM created for it is gone. Both were gone in 34 seconds.",
         notes=[("Namespace first", "TLM deletes the ExtendedNamespace in the foreground, so "
                 "<code>tenant-&lt;name&gt;</code> and everything in it are deleted."),
                ("Apps clean up after themselves", "Each Helm operator uninstalls its release, and CloudNativePG "
                 "deletes the database. TLM never removes another controller's finalizer."),
                ("Then the Tenant goes", "Only when the namespace is really gone does TLM remove its finalizer "
                 "and let the Tenant go.")]),
    dict(step=11, name="Retire",
         headline="Services can leave the catalog too",
         story="Deleting the search blueprint takes search out of the catalog. The catalog is back to the 8 "
               "blueprints we started with.",
         notes=[("Pruned from tenants", "For any tenant still running it, TLM prunes the resource whose "
                 "blueprint no longer applies, and its Helm operator uninstalls the release."),
                ("No restart", "Neither adding nor removing a blueprint needs a TLM rebuild or restart."),
                ("The whole run", "From the first Tenant to the last cleanup, the walkthrough took 168 seconds.")]),
]

COVER_PHASES = ["Register", "Declare", "Provision", "Route", "Invite", "Use", "Observe", "Isolate", "Extend", "Offboard", "Retire"]

ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")


def width(line):
    return sum(2 if unicodedata.east_asian_width(c) in "WF" else 1 for c in ANSI.sub("", line))


def tool(name):
    found = shutil.which(name) or str(Path.home() / ".cargo/bin" / name)
    if not os.access(found, os.X_OK):
        sys.exit(f"walkthrough-slides: {name} not found")
    return found


def steps_from(cast):
    """Returns {step: raw output text} and the cast's column count. Step 1 includes the preflight line."""
    lines = cast.read_text().splitlines()
    cols = json.loads(lines[0])["term"]["cols"]
    out = "".join(e[2] for e in map(json.loads, lines[1:]) if e[1] == "o").replace("\r\n", "\n")
    heads = list(re.finditer(r"^.*## (\d+)\. .*$", out, re.M))
    steps = {}
    for i, m in enumerate(heads):
        end = heads[i + 1].start() if i + 1 < len(heads) else len(out)
        steps[int(m.group(1))] = out[0 if i == 0 else m.start():end].strip("\n")
    return steps, cols


def slide_text(steps, phase):
    text = steps[phase["step"]]
    split = next((p["split"] for p in PHASES if p["step"] == phase["step"] and "split" in p), None)
    if split is None:
        return text
    lines = text.split("\n")
    cut = next(n for n, line in enumerate(lines) if ANSI.sub("", line).startswith(split))
    return "\n".join(lines[cut:] if phase.get("part") == 2 else lines[:cut])


def render(agg, text, cols, png, work):
    cols = min(cols, max(width(line) for line in text.split("\n")) + 1)  # as wide as the longest line
    rows = sum(max(1, -(-width(line) // cols)) for line in text.split("\n")) + 1
    cast = work / (png.stem + ".cast")
    header = {"version": 3, "term": {"cols": cols, "rows": rows}}
    cast.write_text(json.dumps(header) + "\n"
                    + json.dumps([0.1, "o", "\x1b[?25l" + text.replace("\n", "\r\n")]) + "\n")
    gif = work / (png.stem + ".gif")
    subprocess.run([agg, "--quiet", "--font-size", str(FONT_SIZE), "--theme", "asciinema",
                    "--last-frame-duration", "1", str(cast), str(gif)], check=True)
    with Image.open(gif) as im:
        im.seek(im.n_frames - 1)
        im.convert("RGB").save(png)
        return im.size


# The two layouts and the box each gives the terminal output, in CSS pixels.
LAYOUTS = {"stacked": (1192, 352), "side": (700, 448)}


def pick_layout(size, cap):
    """The layout that draws the image largest, and that scale. <cap> is the largest scale allowed."""
    w, h = size
    scales = {name: min(bw / w, bh / h, cap) for name, (bw, bh) in LAYOUTS.items()}
    name = max(scales, key=scales.get)
    return name, scales[name]


def tracker(current):
    dots = []
    for i, name in enumerate(COVER_PHASES, 1):
        state = "done" if i < current else "now" if i == current else "next"
        dots.append(f'<span class="dot {state}" title="{name}"></span>')
    return '<div class="tracker">' + "".join(dots) + "</div>"


def phase_slide(n, phase, png, size):
    layout, scale = pick_layout(size, 1.0 if "image" in phase else MAX_TEXT_PX / FONT_SIZE)
    number = COVER_PHASES.index(phase["name"]) + 1
    notes = "".join(f'<div class="note"><h4>{html.escape(t)}</h4><p>{body}</p></div>' for t, body in phase["notes"])
    return f"""<section class="slide phase {layout}">
  <div class="top">
    <div class="eyebrow">Phase {number} of {len(COVER_PHASES)} &middot; {phase["name"]}</div>{tracker(number)}
  </div>
  <h2>{html.escape(phase["headline"])}</h2>
  <p class="story">{html.escape(phase["story"])}</p>
  <div class="body">
    <figure class="term"><div class="bar"><i></i><i></i><i></i></div>
      <img src="{png.as_uri()}" style="width:{size[0] * scale:.0f}px"></figure>
    <div class="notes">{notes}</div>
  </div>
  <footer><span>TLM &middot; tenant onboarding</span><span>{n}</span></footer>
</section>"""


COVER = """<section class="slide cover">
  <div class="kicker">Tenant Lifecycle Management</div>
  <h1>How a tenant is onboarded<br>with <span>TLM</span></h1>
  <p class="lede">TLM turns one Tenant resource into an isolated tenant in any Kubernetes cluster: its own namespace,
  certificates, data stores, app services and subdomain. When the Tenant is deleted, every resource TLM created
  for it is removed again.</p>
  <p class="lede">We follow two customers of Nexus, a multi-channel conversational chat application, through every
  phase. The screenshots are from a local kind cluster.</p>
  <ol class="journey">""" + "".join(f"<li><b>{i}</b>{p}</li>" for i, p in enumerate(COVER_PHASES, 1)) + """</ol>
</section>"""

CLOSING = """<section class="slide cover closing">
  <div class="kicker">Why run an app as tenants on TLM</div>
  <h1>One resource per customer, one platform for every tenant</h1>
  <p class="counts"><b>1</b> Tenant resource per customer <i></i> <b>2</b> TLM operators <i></i>
  <b>8</b> ServiceBlueprints describe Nexus</p>
  <div class="pillars">
    <div><h3>Isolation and integrity</h3><p>Every tenant gets its own namespace, default-deny network policies,
    a certificate per service, its own JWT key, and its own Postgres and Redis.</p></div>
    <div><h3>Scale by declaration</h3><p>A customer is one Tenant. Its plan sets replicas, autoscaling and
    disruption budgets, and the webhook rejects a Tenant that doesn't fit the catalog.</p></div>
    <div><h3>Separation of responsibility</h3><p>The app team owns its blueprints, charts and Helm operators.
    The platform owns namespaces, certificates, routes and observability. TLM never names the app.</p></div>
    <div><h3>The whole lifecycle</h3><p>TLM invites the first admin, rolls a new service out to every tenant it
    applies to without a restart, and removes every resource it created when the Tenant goes.</p></div>
  </div>
</section>"""

# CNCF brand palette: Blue #0086FF, Black #000000, Turquoise #93EAFF, Pink #D62293, Stone #E5E5E5, White.
CSS = """
@page { size: 1280px 720px; margin: 0; }
* { box-sizing: border-box; }
body { margin: 0; font-family: "Ubuntu Sans", "Noto Sans", sans-serif; color: #000; }
code { font-family: "Ubuntu Sans Mono", "DejaVu Sans Mono", monospace; font-size: .92em; color: #0060b8;
       background: #eef5ff; padding: 0 4px; border-radius: 3px; }
.slide { width: 1280px; height: 720px; page-break-after: always; overflow: hidden; position: relative; }

.phase { padding: 30px 44px 0; background: #fff; display: flex; flex-direction: column; }
.phase::before { content: ""; position: absolute; left: 0; top: 0; bottom: 0; width: 8px; background: #0086FF; }
.top { display: flex; justify-content: space-between; align-items: center; }
.eyebrow { font-size: 14px; font-weight: 700; letter-spacing: .12em; text-transform: uppercase; color: #0086FF; }
.tracker { display: flex; gap: 7px; }
.dot { width: 22px; height: 6px; border-radius: 3px; background: #E5E5E5; }
.dot.done { background: #0086FF; }
.dot.now { background: #D62293; }
h2 { margin: 10px 0 6px; font-size: 32px; line-height: 1.15; font-weight: 700; }
.story { margin: 0 0 16px; font-size: 17px; line-height: 1.45; color: #333; max-width: 1150px; }
.body { flex: 1; display: flex; gap: 26px; min-height: 0; }
.stacked .body { flex-direction: column; gap: 16px; }
.term { margin: 0; align-self: flex-start; background: #121314; border-radius: 10px; overflow: hidden;
        box-shadow: 0 6px 18px rgba(0, 0, 0, .18); }
.term .bar { height: 22px; background: #2a2b2e; display: flex; gap: 7px; align-items: center; padding: 0 10px; }
.term .bar i { width: 10px; height: 10px; border-radius: 50%; background: #555; }
.term .bar i:first-child { background: #D62293; } .term .bar i:nth-child(2) { background: #93EAFF; }
.term .bar i:nth-child(3) { background: #0086FF; }
.term img { display: block; margin: 10px 12px 12px; }
.notes { display: flex; flex-direction: column; gap: 12px; flex: 1; }
.stacked .notes { flex-direction: row; flex: 0 0 auto; }
.side .note { flex: 0 0 auto; }
.note { flex: 1; background: #F5F5F5; border-top: 4px solid #0086FF; border-radius: 4px; padding: 12px 16px; }
.note:nth-child(2) { border-top-color: #93EAFF; } .note:nth-child(3) { border-top-color: #D62293; }
.note h4 { margin: 0 0 5px; font-size: 15px; font-weight: 700; }
.note p { margin: 0; font-size: 14.5px; line-height: 1.42; color: #222; }
footer { height: 40px; display: flex; justify-content: space-between; align-items: center; font-size: 12px;
         color: #777; border-top: 1px solid #E5E5E5; margin-top: 12px; }

.cover { background: #000; color: #fff; padding: 64px 72px; display: flex; flex-direction: column;
         justify-content: center; }
.cover > * { position: relative; z-index: 1; }
.cover::after { content: ""; position: absolute; z-index: 0; right: -120px; top: -120px; width: 420px; height: 420px;
                border-radius: 50%; background: radial-gradient(circle, rgba(0,134,255,.55), rgba(0,134,255,0) 70%); }
.kicker { font-size: 15px; font-weight: 700; letter-spacing: .16em; text-transform: uppercase; color: #93EAFF; }
.cover h1 { font-size: 54px; line-height: 1.08; margin: 14px 0 22px; font-weight: 700; }
.cover h1 span { color: #0086FF; }
.lede { font-size: 19px; line-height: 1.5; color: #d8d8d8; max-width: 1000px; margin: 0 0 12px; }
.journey { list-style: none; padding: 0; margin: 34px 0 0; display: flex; gap: 8px; }
.journey li { flex: 1; border-top: 3px solid #0086FF; padding-top: 10px; font-size: 15px; color: #fff; }
.journey li:nth-child(n+9) { border-top-color: #D62293; }
.journey li b { display: block; font-size: 22px; color: #93EAFF; margin-bottom: 2px; }
.counts { font-size: 19px; color: #d8d8d8; margin: 0 0 30px; }
.counts b { color: #93EAFF; font-size: 26px; margin-right: 4px; }
.counts i { display: inline-block; width: 6px; height: 6px; border-radius: 50%; background: #D62293; margin: 0 14px 4px; }
.pillars { display: flex; gap: 16px; }
.pillars div { flex: 1; background: #111; border-top: 4px solid #0086FF; border-radius: 6px; padding: 18px 18px 20px; }
.pillars div:nth-child(2) { border-top-color: #93EAFF; } .pillars div:nth-child(3) { border-top-color: #D62293; }
.pillars div:nth-child(4) { border-top-color: #E5E5E5; }
.pillars h3 { margin: 0 0 10px; font-size: 20px; color: #fff; }
.pillars p { margin: 0; font-size: 15.5px; line-height: 1.5; color: #cfcfcf; }
"""


def main():
    agg, chrome = tool("agg"), tool("google-chrome")
    steps, cols = steps_from(CAST)
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        pages = [COVER]
        for n, phase in enumerate(PHASES, 2):
            if "image" in phase:  # a screenshot we keep next to the cast, such as the trace in Grafana
                png = ROOT / phase["image"]
                with Image.open(png) as im:
                    size = im.size
            else:
                png = work / f"slide-{n:02d}.png"
                size = render(agg, slide_text(steps, phase), cols, png, work)
            pages.append(phase_slide(n, phase, png, size))
        pages.append(CLOSING)
        page = work / "slides.html"
        page.write_text("<!DOCTYPE html><html><head><meta charset='utf-8'>"
                        "<title>How a tenant is onboarded with TLM</title>"
                        f"<style>{CSS}</style></head><body>" + "\n".join(pages) + "</body></html>")
        PDF.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run([chrome, "--headless", "--disable-gpu", "--no-pdf-header-footer",
                        "--allow-file-access-from-files", f"--print-to-pdf={PDF}", page.as_uri()],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    print(f"wrote {PDF.relative_to(ROOT) if PDF.is_relative_to(ROOT) else PDF} ({len(pages)} pages)")


if __name__ == "__main__":
    main()
