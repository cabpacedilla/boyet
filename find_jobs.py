#!/usr/bin/env python3
"""
Career Intelligence Engine – JobStreet scraper (v3, aligned)
============================================================
Output contract (pipe-delimited):
    id|title|company|url|description                    (default, 5 fields)
    id|title|company|url|description|salary_min|salary_max  (with JS_EMIT_SALARY=1)

Fixes vs v2:
  - Two-phase extraction: search page extracts ALL cards first,
    then a SEPARATE detail page fetches descriptions.
    (v2 failed because detail_page.goto() destroyed search-page handles.)
  - Company name strips trailing " | Location" suffix.
  - Salary range extracted from description text (opt-in via JS_EMIT_SALARY=1)
    so Bash can filter ≥100k once its schema is updated.
  - Portal status reports {loaded, jobs} — you can see which portal actually
    produces data vs. silently returns 0.
  - Description cache flushed on exit even on error paths (atexit).

Env:
  JS_MAX_DESC_PER_QUERY   Max detail fetches per keyword         (default 5)
  JS_HEADLESS             "false" to run visible (Cloudflare)    (default true)
  JS_EMIT_SALARY          "1" to append salary_min|salary_max    (default 0)

Prereq: pip install playwright && playwright install chromium
"""
import asyncio
import atexit
import hashlib
import json
import os
import random
import re
import sys
import urllib.parse
from pathlib import Path
from playwright.async_api import async_playwright

# ─── Config ──────────────────────────────────────────────────────────────────
CACHE_FILE            = Path.home() / ".cache" / "cie" / "js_descriptions.jsonl"
MAX_DESC_PER_QUERY    = int(os.environ.get("JS_MAX_DESC_PER_QUERY", "5"))
HEADLESS              = os.environ.get("JS_HEADLESS", "true").lower() == "true"
EMIT_SALARY           = os.environ.get("JS_EMIT_SALARY", "0") == "1"

_cache: dict[str, str] = {}


# ─── Cache ───────────────────────────────────────────────────────────────────
def load_cache():
    if not CACHE_FILE.exists():
        return
    try:
        with CACHE_FILE.open() as f:
            for line in f:
                try:
                    d = json.loads(line)
                    if d.get("desc"):
                        _cache[d["url"]] = d["desc"]
                except Exception:
                    pass
    except Exception as e:
        print(f"WARN: cache load failed: {e}", file=sys.stderr)


def save_cache():
    if not _cache:
        return
    try:
        CACHE_FILE.parent.mkdir(parents=True, exist_ok=True)
        tmp = CACHE_FILE.with_suffix(".tmp")
        with tmp.open("w") as f:
            for url, desc in _cache.items():
                if desc:
                    f.write(json.dumps({"url": url, "desc": desc}) + "\n")
        tmp.replace(CACHE_FILE)
    except Exception as e:
        print(f"WARN: cache save failed: {e}", file=sys.stderr)


atexit.register(save_cache)


# ─── Stable ID helpers ──────────────────────────────────────────────────────
def stable_hash(s: str) -> str:
    return hashlib.sha256(s.encode()).hexdigest()[:12]


def js_id_from_url(url: str) -> str | None:
    m = re.search(r'/job/(\d+)', url)
    return m.group(1) if m else None


def li_id_from_url(url: str) -> str | None:
    m = re.search(r'/jobs/view/(\d+)', url)
    return m.group(1) if m else None


def in_id_from_url(url: str) -> str | None:
    m = re.search(r'[?&]jk=([a-zA-Z0-9]+)', url)
    return m.group(1) if m else None


# ─── Search URL builders ────────────────────────────────────────────────────
def js_search_url(query: str) -> str:
    """ph.jobstreet.com/{kebab-query}-jobs (post-2023 format)."""
    q = query.lower()
    q = re.sub(r'[^a-z0-9\s-]', ' ', q)   # strip ( ) " OR AND : etc.
    q = re.sub(r'\s+', '-', q.strip())
    return f"https://ph.jobstreet.com/{q}-jobs"


# ─── Salary extraction from description text ────────────────────────────────
def extract_salary_from_text(desc: str) -> tuple[int | None, int | None]:
    """
    Extract PHP monthly salary range from job description.
    Returns (min, max) or (None, None) if not found / not in sane monthly range.

    Matches:
      - "Php 104,000 to 142,000"
      - "PHP 104,000 - 142,000"
      - "₱104,000 – ₱142,000"
      - "104,000 to 142,000 PHP"

    Skips if "annual"/"per annum"/"yearly" appears without a countervailing
    "monthly"/"per month" marker.
    Discards out-of-range results (sane monthly QA/tech range: 30k–500k PHP).
    """
    if not desc:
        return None, None
    if re.search(r'\b(annual|per annum|yearly|/year|/yr)\b', desc, re.I):
        if not re.search(r'\b(monthly|per month|/month|/mo)\b', desc, re.I):
            return None, None

    patterns = [
        r'(?:php|₱)\s*([\d,]{3,})\s*(?:to|[-–—])\s*(?:php\s*|₱\s*)?([\d,]{3,})',
        r'([\d,]{3,})\s*(?:to|[-–—])\s*([\d,]{3,})\s*(?:php|pesos|₱)',
    ]
    for pat in patterns:
        m = re.search(pat, desc, re.I)
        if m:
            try:
                lo = int(m.group(1).replace(',', ''))
                hi = int(m.group(2).replace(',', ''))
                if 30000 <= lo <= 500000 and 30000 <= hi <= 500000 and lo <= hi:
                    return lo, hi
            except ValueError:
                pass
    return None, None


# ─── JobStreet card extraction ──────────────────────────────────────────────
async def extract_js_card(card) -> dict | None:
    """Extract one card's metadata. NO navigation — card must belong to current page."""
    try:
        job_id = await card.get_attribute("data-job-id")
        if not job_id:
            return None

        # Title: prefer aria-label on article (avoids fighting nested selectors)
        title = (await card.get_attribute("aria-label") or "").strip()
        if not title:
            t = await card.query_selector("h3")
            if t:
                title = (await t.inner_text()).strip()
        if not title:
            return None

        # Company: try dedicated element, fall back to /companies/ link
        company = ""
        c = await card.query_selector("[data-automation='jobCompany']")
        if c:
            company = (await c.inner_text()).strip()
        if not company:
            c = await card.query_selector("a[href^='/companies/']")
            if c:
                company = (await c.inner_text()).strip()

        # Strip trailing " | Manila" / " | Makati City" from company field.
        # JobStreet nests location into the same text node on some renders.
        if " | " in company:
            company = company.split(" | ", 1)[0].strip()

        return {
            "id":      f"js-{job_id}",
            "title":   title,
            "company": company or "(company not shown)",
            "url":     f"https://ph.jobstreet.com/job/{job_id}",
        }
    except Exception as e:
        print(f"WARN: js card extract failed: {e}", file=sys.stderr)
        return None


async def fetch_js_description(page, url: str) -> str:
    """Fetch description on the DEDICATED detail page (never the search page)."""
    if url in _cache:
        return _cache[url]
    try:
        await page.goto(url, wait_until="domcontentloaded", timeout=20000)
        await page.wait_for_timeout(800)

        title = await page.title()
        if "Attention Required" in title or "Just a moment" in title:
            print(f"WARN: JS detail Cloudflare on {url}", file=sys.stderr)
            return ""

        # Wait up to 3s for description container to appear (SPA hydration)
        try:
            await page.wait_for_selector(
                "[data-automation='jobAdDetails'], "
                "[data-automation='jobDescription'], "
                "[data-testid='jobAdDetails']",
                timeout=3000,
            )
        except Exception:
            pass  # fall through to manual probe

        for sel in (
            "[data-automation='jobAdDetails']",
            "[data-automation='jobDescription']",
            "[data-testid='jobAdDetails']",
            "[data-automation='job-detail']",
            "[data-automation='jobDetails']",
            "article",
            "main",
        ):
            el = await page.query_selector(sel)
            if el:
                txt = (await el.inner_text()).strip()
                if len(txt) > 50:
                    txt = re.sub(r'\s+', ' ', txt)[:8000]
                    _cache[url] = txt
                    return txt
        return ""
    except Exception as e:
        print(f"WARN: desc fetch failed for {url}: {e}", file=sys.stderr)
        return ""


# ─── Portal: JobStreet (primary) ────────────────────────────────────────────
async def scrape_jobstreet(search_page, detail_page, query: str) -> tuple[list[str], bool]:
    """
    Two-phase extraction:
      Phase 1: extract ALL card metadata from search_page (no navigation).
      Phase 2: fetch descriptions on detail_page (search_page untouched).

    The v2 bug was that detail_page.goto() during Phase 1 destroyed the
    search page's element handles after the first card. Splitting the pages
    keeps the search page stable while we navigate elsewhere.
    """
    try:
        url = js_search_url(query)
        print(f"INFO: JS url: {url}", file=sys.stderr)
        await search_page.goto(url, wait_until="domcontentloaded", timeout=30000)
        await search_page.wait_for_timeout(3000)

        title = await search_page.title()
        if "Attention Required" in title or "Just a moment" in title:
            print(f"WARN: JS Cloudflare challenge on {url}", file=sys.stderr)
            return [], False

        cards = await search_page.query_selector_all(
            "article[data-automation='normalJob'], "
            "article[data-automation='premiumJob']"
        )
        if not cards:
            print(f"INFO: JS zero cards for '{query}'", file=sys.stderr)
            return [], True  # page worked, query returned no results

        # ─── PHASE 1: metadata extraction (search_page MUST stay put) ───
        jobs: list[dict] = []
        for card in cards[:20]:
            info = await extract_js_card(card)
            if info:
                jobs.append(info)
        print(f"INFO: JS extracted {len(jobs)}/{len(cards)} cards for '{query}'",
              file=sys.stderr)

        # ─── PHASE 2: description fetch (detail_page navigates freely) ───
        for i, job in enumerate(jobs):
            if i < MAX_DESC_PER_QUERY:
                job["description"] = await fetch_js_description(detail_page, job["url"])
                await asyncio.sleep(random.uniform(0.8, 1.8))
            else:
                job["description"] = ""

        # ─── PHASE 3: emit ───
        lines = []
        for j in jobs:
            base = (f"{j['id']}|{j['title']}|{j['company']}|{j['url']}"
                    f"|{j.get('description', '')}")
            if EMIT_SALARY:
                lo, hi = extract_salary_from_text(j.get("description", ""))
                base += f"|{lo if lo is not None else ''}|{hi if hi is not None else ''}"
            lines.append(base)
        return lines, True
    except Exception as e:
        print(f"WARN: JS portal failed: {e}", file=sys.stderr)
        return [], False


# ─── Portal: Mynimo (Cebu-local) ────────────────────────────────────────────
async def scrape_mynimo(page, query: str) -> tuple[list[str], bool]:
    try:
        q = urllib.parse.quote_plus(query)
        url = f"https://www.mynimo.com/cebu-jobs/search?q={q}"
        await page.goto(url, wait_until="domcontentloaded", timeout=30000)
        await page.wait_for_timeout(2000)

        cards = await page.query_selector_all(".job-item")
        if not cards:
            return [], True

        lines = []
        for card in cards[:12]:
            try:
                t = await card.query_selector(".job-title")
                c = await card.query_selector(".company-name")
                a = await card.query_selector("a")
                if not (t and a):
                    continue
                title  = (await t.inner_text()).strip()
                comp   = (await c.inner_text()).strip() if c else ""
                href   = (await a.get_attribute("href") or "").strip()
                full   = f"https://www.mynimo.com{href}" if href.startswith("/") else href
                jid    = stable_hash(full)
                base   = f"my-{jid}|{title}|{comp}|{full}|"
                if EMIT_SALARY:
                    base += "||"
                lines.append(base)
            except Exception:
                continue
        return lines, True
    except Exception as e:
        print(f"WARN: Mynimo failed: {e}", file=sys.stderr)
        return [], False


# ─── Portal: LinkedIn (best-effort; ~7 cards then login wall) ───────────────
async def scrape_linkedin(page, query: str) -> tuple[list[str], bool]:
    try:
        q = urllib.parse.quote_plus(query)
        url = f"https://www.linkedin.com/jobs/search/?keywords={q}&location=Philippines&f_WT=2"
        await page.goto(url, wait_until="domcontentloaded", timeout=30000)
        await page.wait_for_timeout(2000)

        cards = await page.query_selector_all(".base-card")
        if not cards:
            return [], True

        lines = []
        for card in cards[:12]:
            try:
                t = await card.query_selector(".base-search-card__title")
                c = await card.query_selector(".base-search-card__subtitle")
                a = await card.query_selector("a.base-card__full-link")
                if not (t and a):
                    continue
                title = (await t.inner_text()).strip()
                comp  = (await c.inner_text()).strip() if c else ""
                href  = (await a.get_attribute("href") or "").split("?")[0]
                jid   = li_id_from_url(href) or stable_hash(href)
                base  = f"li-{jid}|{title}|{comp}|{href}|"
                if EMIT_SALARY:
                    base += "||"
                lines.append(base)
            except Exception:
                continue
        return lines, True
    except Exception as e:
        print(f"WARN: LinkedIn failed: {e}", file=sys.stderr)
        return [], False


# ─── Portal: Indeed (best-effort; Cloudflare rate-limits aggressively) ──────
async def scrape_indeed(page, query: str) -> tuple[list[str], bool]:
    try:
        q = urllib.parse.quote_plus(query)
        url = f"https://ph.indeed.com/jobs?q={q}&l=Philippines"
        await page.goto(url, wait_until="domcontentloaded", timeout=30000)
        await page.wait_for_timeout(2000)

        cards = await page.query_selector_all(".job_seen_beacon")
        if not cards:
            return [], True

        lines = []
        for card in cards[:12]:
            try:
                t = await card.query_selector("h2")
                c = await card.query_selector("[data-testid='company-name']")
                a = await card.query_selector("a.jcs-JobTitle")
                if not (t and a):
                    continue
                title = (await t.inner_text()).strip()
                comp  = (await c.inner_text()).strip() if c else ""
                href  = (await a.get_attribute("href") or "")
                if href.startswith("/"):
                    href = f"https://ph.indeed.com{href}"
                jid   = in_id_from_url(href) or stable_hash(href)
                base  = f"in-{jid}|{title}|{comp}|{href}|"
                if EMIT_SALARY:
                    base += "||"
                lines.append(base)
            except Exception:
                continue
        return lines, True
    except Exception as e:
        print(f"WARN: Indeed failed: {e}", file=sys.stderr)
        return [], False


# ─── Main ───────────────────────────────────────────────────────────────────
async def main():
    query = sys.argv[1] if len(sys.argv) > 1 else "Senior QA"
    print(f"INFO: query='{query}' max_desc={MAX_DESC_PER_QUERY} "
          f"emit_salary={EMIT_SALARY}", file=sys.stderr)

    load_cache()

    async with async_playwright() as p:
        browser = await p.chromium.launch(headless=HEADLESS)
        ctx = await browser.new_context(
            locale="en-PH",
            timezone_id="Asia/Manila",
            viewport={"width": 1366, "height": 900},
            user_agent=(
                "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
                "AppleWebKit/537.36 (KHTML, like Gecko) "
                "Chrome/136.0.0.0 Safari/537.36"
            ),
        )
        search_page = await ctx.new_page()   # for search-result HTML
        detail_page = await ctx.new_page()   # for detail-page navigation

        # Prime cf_clearance once — both pages share the context, so both inherit it
        try:
            await search_page.goto("https://ph.jobstreet.com/",
                                   wait_until="domcontentloaded", timeout=20000)
            await search_page.wait_for_timeout(1500)
        except Exception as e:
            print(f"WARN: prime cookie failed: {e}", file=sys.stderr)

        results: list[str] = []
        portal_status: dict[str, dict] = {}

        # JobStreet (primary — 2-page pattern)
        lines, ok = await scrape_jobstreet(search_page, detail_page, query)
        portal_status["jobstreet"] = {"loaded": ok, "jobs": len(lines)}
        results.extend(lines)
        await asyncio.sleep(random.uniform(2, 4))

        # Mynimo
        lines, ok = await scrape_mynimo(search_page, query)
        portal_status["mynimo"] = {"loaded": ok, "jobs": len(lines)}
        results.extend(lines)
        await asyncio.sleep(random.uniform(3, 5))

        # LinkedIn (best-effort)
        lines, ok = await scrape_linkedin(search_page, query)
        portal_status["linkedin"] = {"loaded": ok, "jobs": len(lines)}
        results.extend(lines)
        await asyncio.sleep(random.uniform(3, 5))

        # Indeed (best-effort)
        lines, ok = await scrape_indeed(search_page, query)
        portal_status["indeed"] = {"loaded": ok, "jobs": len(lines)}
        results.extend(lines)

        await browser.close()

    print(f"INFO: portal_status={portal_status}", file=sys.stderr)

    # Fail loudly if nothing loaded — Bash's failed_queries counter relies on this
    if not any(s["loaded"] for s in portal_status.values()):
        print("ERROR: all portals failed to load", file=sys.stderr)
        sys.exit(1)

    # Dedup by ID (stable now, so this actually works)
    seen: set[str] = set()
    for line in results:
        jid = line.split("|", 1)[0]
        if jid and jid not in seen:
            seen.add(jid)
            print(line)


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        sys.exit(130)
    except Exception as e:
        print(f"FATAL: {e}", file=sys.stderr)
        sys.exit(1)
