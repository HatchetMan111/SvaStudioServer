#!/usr/bin/env python3
"""Mobile-UI-Check für SVA Studio (Playwright, Chromium).

Prüft die Login-Seite (Keycloak) über die Root-UI bei 320–430 px:
- kein horizontaler Overflow (scrollWidth <= innerWidth, keine Elemente über den Rand)
- Inputs mit font-size >= 16px (kein iOS-Auto-Zoom)
- Screenshots je Breite
Exit 0 = alle Breiten grün, 1 = mindestens ein Problem.
"""
import argparse
import json
import sys
import time
from pathlib import Path

from playwright.sync_api import sync_playwright

WIDTHS = [320, 360, 375, 390, 414, 430]
JS_METRICS = """() => {
  const doc = document.documentElement;
  const vw = window.innerWidth;
  const bad = [];
  for (const el of document.querySelectorAll('body *')) {
    const r = el.getBoundingClientRect();
    if (r.width > 0 && r.height > 0 && (r.right > vw + 1 || r.left < -1)) {
      const cs = getComputedStyle(el);
      if (cs.visibility === 'hidden' || cs.display === 'none') continue;
      bad.push({tag: el.tagName.toLowerCase(), id: el.id || '', cls: (el.className || '').toString().slice(0, 50), right: Math.round(r.right), left: Math.round(r.left)});
    }
  }
  const inputs = [...document.querySelectorAll('input:not([type=hidden]), select, textarea')].map((el) => {
    const cs = getComputedStyle(el);
    const r = el.getBoundingClientRect();
    return {name: el.name || el.id || '', type: el.type || el.tagName.toLowerCase(), fontSize: parseFloat(cs.fontSize), w: Math.round(r.width), h: Math.round(r.height)};
  });
  const bodyCs = getComputedStyle(document.body);
  return {
    url: location.href,
    innerWidth: vw,
    scrollWidth: Math.max(doc.scrollWidth, document.body ? document.body.scrollWidth : 0),
    bodyOverflowX: bodyCs.overflowX,
    inputs,
    bad: bad.slice(0, 8),
  };
}"""


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", required=True, help="z. B. https://10.120.1.200")
    ap.add_argument("--out", default="/tmp/sva-ui-check")
    ap.add_argument("--shots", action="store_true", help="Screenshots speichern")
    ap.add_argument("--full-name", default="", help="Resolve-Regel: host=ip")
    args = ap.parse_args()
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    extra = []
    if args.full_name and "=" in args.full_name:
        host, ip = args.full_name.split("=", 1)
        extra.append(f"--host-resolver-rules=MAP {host} {ip}")
    failures = []
    with sync_playwright() as p:
        browser = p.chromium.launch(headless=True, args=extra)
        for width in WIDTHS:
            ctx = browser.new_context(ignore_https_errors=True, viewport={"width": width, "height": 800}, device_scale_factor=1)
            page = ctx.new_page()
            page.goto(args.base.rstrip("/") + "/auth/login", wait_until="domcontentloaded", timeout=90000)
            time.sleep(2)
            try:
                page.wait_for_load_state("networkidle", timeout=15000)
            except Exception:
                pass
            m = page.evaluate(JS_METRICS)
            problems = []
            if m["scrollWidth"] > m["innerWidth"]:
                problems.append(f"overflow: scrollWidth {m['scrollWidth']} > {m['innerWidth']}")
            if m["bad"]:
                problems.append(f"elements outside viewport: {m['bad']}")
            if not m["inputs"]:
                problems.append("no inputs found")
            small = [i for i in m["inputs"] if i["fontSize"] < 16]
            if small:
                problems.append(f"inputs < 16px: {small}")
            status = "OK" if not problems else "FAIL"
            print(json.dumps({"width": width, "status": status, "url": m["url"], "scrollWidth": m["scrollWidth"], "innerWidth": m["innerWidth"], "bodyOverflowX": m["bodyOverflowX"], "inputs": m["inputs"], "problems": problems}, ensure_ascii=False))
            if args.shots:
                page.screenshot(path=str(out / f"mobile-{width}.png"), full_page=True)
            if problems:
                failures.append((width, problems))
            ctx.close()
        browser.close()
    print(f"SUMMARY: {len(WIDTHS) - len(failures)}/{len(WIDTHS)} widths OK")
    if failures:
        for width, problems in failures:
            print(f"FAIL {width}px: {'; '.join(problems)}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
