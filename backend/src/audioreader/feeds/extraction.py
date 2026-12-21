"""Shared extraction and sanitization for linked feeds, URL saves and browser captures."""

import re
from urllib.parse import urlsplit, urlunsplit

import nh3
import trafilatura
from lxml import html as lxml_html

from audioreader.feeds.graphics import protect_graphics
from audioreader.feeds.images import normalise_images
from audioreader.feeds.video import extract_with_videos, normalise_frames
from audioreader.page_capture import (
    flattened_article,
    flattened_body,
    missing_prose,
    normalise_link_labels,
    publisher_body,
    remove_note_markers,
    short_illustrated_body,
    social_post_author,
    social_title,
    substantial_paragraphs,
)
from audioreader.text import article_text, word_count

#: MathML's presentation elements, on top of nh3's own allowlist, so a formula
#: survives the trip to the reader. `semantics`/`annotation` are deliberately
#: absent: an annotation carries the original TeX, which browsers hide and a
#: screen reader would happily read out.
_MATHML_TAGS = {
    "math", "merror", "mfrac", "mi", "mmultiscripts", "mn", "mo", "mover", "mpadded",
    "mphantom", "mprescripts", "mroot", "mrow", "ms", "mspace", "msqrt", "mstyle",
    "msub", "msubsup", "msup", "mtable", "mtd", "mtext", "mtr", "munder", "munderover",
    "none",
}  # fmt: skip

_ALLOWED_TAGS = nh3.ALLOWED_TAGS | _MATHML_TAGS | {"iframe"}

#: Operators carry most of MathML's fine typesetting: which brackets grow to
#: the height of what they hold, how much air sits either side of a sign.
_OPERATOR_ATTRIBUTES = {
    "accent", "fence", "largeop", "lspace", "maxsize", "minsize",
    "movablelimits", "rspace", "separator", "stretchy", "symmetric",
}  # fmt: skip

#: Enough of MathML's attributes for a formula to keep its shape — how a table
#: of equations lines up, which fences stretch, where the spaces are.
_ALLOWED_ATTRIBUTES = {
    **nh3.ALLOWED_ATTRIBUTES,
    "iframe": {"src", "title", "loading", "sandbox", "allow", "allowfullscreen", "referrerpolicy"},
    # The reader gives a display formula a box of its own to scroll in.
    "span": {"class"},
    "math": {"display", "xmlns"},
    "mfrac": {"linethickness"},
    "mi": {"mathvariant"},
    "mn": {"mathvariant"},
    "mo": _OPERATOR_ATTRIBUTES,
    "mover": {"accent"},
    "mpadded": {"depth", "height", "lspace", "voffset", "width"},
    "ms": {"lquote", "rquote"},
    "mspace": {"depth", "height", "width"},
    "mstyle": {"displaystyle", "mathvariant", "scriptlevel"},
    "mtable": {"columnalign", "columnspacing", "displaystyle", "frame", "rowalign", "rowspacing"},
    "mtd": {"columnalign", "columnspan", "rowalign", "rowspan"},
    "mtext": {"mathvariant"},
    "mtr": {"columnalign", "rowalign"},
    "munder": {"accentunder"},
    "munderover": {"accent", "accentunder"},
}

#: Tags stripped along with everything inside them, rather than unwrapped:
#: the text of a script is not prose, and neither is a TeX annotation.
_STRIPPED_WHOLE = {"script", "style", "annotation", "annotation-xml"}


def sanitised(html: str | None) -> str:
    """Feed or page markup reduced to what is safe to render.

    Scripts, arbitrary frames, event handlers and inline styles are removed.
    Recognised video players get canonical URLs and app-controlled permissions;
    clients block scripts in the article while allowing isolated player frames.
    """
    if not html:
        return ""
    html, graphics = protect_graphics(normalise_frames(html))
    clean = nh3.clean(
        html,
        tags=_ALLOWED_TAGS,
        attributes=_ALLOWED_ATTRIBUTES,
        clean_content_tags=_STRIPPED_WHOLE,
    ).strip()
    for token, image in graphics.items():
        clean = clean.replace(token, image)
    return clean


def normalize_url(url: str) -> str:
    """Only remove fragments and default ports. Queries can identify private resources."""
    parts = urlsplit(url)
    if (
        parts.scheme not in {"http", "https"}
        or not parts.hostname
        or parts.username is not None
        or parts.password is not None
        or parts.port not in {None, 80, 443}
    ):
        raise ValueError("Use a public HTTP or HTTPS address without login details")
    host = parts.hostname.lower()
    if ":" in host:
        host = f"[{host}]"
    port = parts.port
    if port and (parts.scheme, port) not in {("http", 80), ("https", 443)}:
        host += f":{port}"
    return urlunsplit((parts.scheme.lower(), host, parts.path or "/", parts.query, ""))


_CUTOFF = re.compile(
    r"(?:subscribe|sign in|log in|register) to (?:continue(?: reading)?|read (?:more|on|"
    r"the (?:full|rest of (?:this|the)) article))"
    r"|unlock (?:this|the) article",
    re.I,
)


def subscription_cutoff(text: str) -> bool:
    """Only treat a short closing prompt as a wall, not a mention in the prose."""
    last = text.rsplit("\n\n", 1)[-1].strip()
    return len(last) <= 200 and bool(_CUTOFF.match(last))


def _generic_body(page, selected) -> str:
    hints = page.xpath('//title/text() | //meta[@property="og:title"]/@content')
    bounded = flattened_article(selected, hints)
    # Some publishers use one semantic main or articleBody without an article tag.
    if not selected and not page.xpath("//article"):
        roots = page.xpath('//*[@itemprop="articleBody"]') or page.xpath("//main")
        if len(roots) == 1:
            selected = roots
    evidence = substantial_paragraphs(selected)
    if selected:
        # Extraction may discard the subscription prompt along with page furniture.
        paragraphs = selected[-1].xpath(".//p[not(ancestor::aside or ancestor::footer or ancestor::nav)]")
        if paragraphs and subscription_cutoff(paragraphs[-1].text_content()):
            return ""
    source = lxml_html.tostring(page, encoding="unicode")
    html = extract_with_videos(bounded or source)
    if bounded and (not html or missing_prose(evidence, html)):
        html = extract_with_videos(source)
    if missing_prose(evidence, html):
        # Retry only the identified story. Multiple nodes here share a publisher ID.
        # Some extractors drop note controls or flatten them into plain digits.
        # Compare the same prose on both sides, preserving the original first pass.
        if remove_note_markers(selected):
            evidence = substantial_paragraphs(selected)
        retry = "<article>" + "".join(flattened_body(node) for node in selected) + "</article>"
        html = extract_with_videos(retry, favor_recall=True)
        if missing_prose(evidence, html):
            return ""
    return html


def extract(
    raw: str, *, browser: bool = False, url: str | None = None, article: bool = False
) -> tuple[str, str | None]:
    try:
        page = lxml_html.document_fromstring(raw)
    except Exception:  # noqa: BLE001 - lxml raises C-level parser error types on malformed HTML
        # lxml exposes platform-specific parser exception classes from its C module.
        return "", None
    # The Nation marks even explicitly free articles as paid in its JSON-LD.
    # Honor its specific no-paywall tag; do not relax the guard for other sites
    # or infer access from the amount of text delivered behind a paywall.
    nation_free = urlsplit(url or "").hostname in {"thenation.com", "www.thenation.com"} and any(
        "no-paywall" in {tag.strip().lower() for tag in tags.split(",")}
        for tags in page.xpath('//head/meta[@name="sailthru.tags"]/@content')
    )
    if not browser and not nation_free and '"isAccessibleForFree":false' in raw.replace(" ", "").replace("\n", ""):
        return "", None
    metadata = trafilatura.extract_metadata(raw)
    normalise_images(page, url or "")
    normalise_link_labels(page)
    # Also protect URL saves and queued captures from older clients. Only Safari
    # can resolve stylesheet visibility; here we can remove explicit hidden nodes.
    for node in list(page.iter()):
        if not isinstance(node.tag, str):
            continue
        style = node.get("style", "")
        if (
            node.get("hidden") is not None
            or node.get("aria-hidden", "").lower() == "true"
            or re.search(
                r"(?:^|;)\s*(?:display\s*:\s*none|visibility\s*:\s*(?:hidden|collapse)|"
                r"content-visibility\s*:\s*hidden)\s*(?:!important\s*)?(?:;|$)",
                style,
                re.IGNORECASE,
            )
        ):
            if node.getparent() is not None:
                node.drop_tree()
    if article:
        # This is a format declaration, not a trust boundary: sanitize everything.
        # Identity must be carried by the same envelope as the extracted body.
        canonical = page.xpath('//link[@rel="canonical"]/@href')
        bodies = page.xpath("//body/article")
        try:
            matches = len(canonical) == 1 and url and normalize_url(canonical[0]) == normalize_url(url)
        except ValueError:
            matches = False
        if not browser or not matches or len(bodies) != 1 or len(page.xpath("//article")) != 1:
            return "", None
        html = lxml_html.tostring(bodies[0], encoding="unicode")
    else:
        groups = {}
        for index, node in enumerate(page.xpath("//article[not(ancestor::article)]")):
            key = node.get("elid") or node.get("itemid") or node.get("data-article-id") or f"node-{index}"
            groups.setdefault(key, []).append(node)
        candidates = [
            nodes
            for nodes in groups.values()
            if sum(len(p.text_content().strip()) for node in nodes for p in node.xpath(".//p")) >= 350
        ]
        if len(candidates) > 1:
            hints = page.xpath('//title/text() | //meta[@property="og:title"]/@content')
            matches = []
            for nodes in candidates:
                headings = [h.text_content() for node in nodes for h in node.xpath(".//h1")]
                if any(_matching_headline(heading, hint) for heading in headings for hint in hints):
                    matches.append(nodes)
            if len(matches) != 1:
                return "", None
            for nodes in groups.values():
                if nodes is not matches[0]:
                    for node in nodes:
                        node.drop_tree()
        html = publisher_body(page, url)
        if html is None and url:
            canonical = page.xpath('//link[@rel="canonical"]/@href')
            try:
                if len(canonical) == 1 and normalize_url(canonical[0]) == normalize_url(url):
                    html = short_illustrated_body(page)
            except ValueError:
                pass
        if html is None:
            selected = candidates[0] if candidates else []
            if len(candidates) > 1:
                selected = matches[0]
            html = _generic_body(page, selected)
            if (
                not candidates
                and word_count(article_text(html)) < 120
                and re.match(
                    r"\s*(?:sponsored by|advertisement|subscribe to (?:our|the) newsletter|sign in|log in)\b",
                    article_text(html),
                    re.IGNORECASE,
                )
            ):
                return "", None
    html = sanitised(html)
    text = article_text(html)
    if subscription_cutoff(text):
        return "", None
    if word_count(text) < 120 and re.search(
        r"subscribe to (?:continue|read)|sign in to (?:continue|read)|"
        r"already a subscriber|unlock (?:this|the) article",
        text,
        re.IGNORECASE,
    ):
        return "", None
    title = metadata.title[:500] if metadata and metadata.title else None
    if social_post_author(url) and html:
        selected = lxml_html.fromstring(html)
        headings = selected.xpath(".//h1")
        headline = headings[0].text_content() if len(headings) == 1 else None
        article_titles = page.xpath('//*[@data-testid="twitterArticleTitle"]')
        if len(article_titles) == 1:
            headline = article_titles[0].text_content()
        declared_title = page.xpath("//title/text()")
        title = social_title(url, declared_title[0] if declared_title else title or "", text, headline)
    return html, title


def _matching_headline(heading: str, hint: str) -> bool:
    words = re.findall(r"\w+", heading.lower())
    other = set(re.findall(r"\w+", hint.lower()))
    return len(words) >= 3 and sum(word in other for word in words) / len(words) >= 0.75
