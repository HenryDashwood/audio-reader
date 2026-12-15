"""Keep recognised video players without trusting publisher iframe attributes."""

import re
from html import escape
from urllib.parse import parse_qs, urlencode, urlsplit
from uuid import uuid4

import trafilatura
from lxml import html as lxml_html

from audioreader.feeds.images import inline_raster_format


def embed_url(value: str) -> str | None:
    try:
        url = urlsplit(value)
        if url.scheme not in {"https", "http", ""} or not url.netloc or url.username or url.password:
            return None
        if url.port not in {None, 80, 443}:
            return None
    except ValueError:
        return None
    host = (url.hostname or "").lower()
    query = parse_qs(url.query)
    if host in {"youtube.com", "www.youtube.com", "youtube-nocookie.com", "www.youtube-nocookie.com"}:
        if not re.fullmatch(r"/embed/[A-Za-z0-9_-]{11}", url.path):
            return None
        params = {"playsinline": "1"}
        for key in ("start", "end"):
            value = query.get(key, [""])[0]
            if re.fullmatch(r"[0-9]{1,8}", value):
                params[key] = value
        return f"https://www.youtube-nocookie.com{url.path}?{urlencode(params)}"
    if host == "player.vimeo.com" and re.fullmatch(r"/video/[0-9]+", url.path):
        params = {"dnt": "1"}
        token = query.get("h", [""])[0]
        if re.fullmatch(r"[A-Za-z0-9]+", token):
            params["h"] = token
        return f"https://player.vimeo.com{url.path}?{urlencode(params)}"
    return None


def normalise_frames(html: str) -> str:
    if "iframe" not in html.lower():
        return html
    page = lxml_html.fragment_fromstring(html, create_parent="div")
    for frame in page.xpath(".//iframe"):
        src = embed_url(frame.get("src", ""))
        if not src:
            frame.drop_tree()
            continue
        title = frame.get("title", "").strip() or "Embedded video"
        tail = frame.tail
        frame.clear()
        frame.tail = tail
        frame.attrib.update(
            {
                "src": src,
                "title": title,
                "loading": "lazy",
                "sandbox": "allow-scripts allow-same-origin allow-presentation",
                "allow": "encrypted-media; fullscreen; picture-in-picture",
                "allowfullscreen": "",
                "referrerpolicy": "strict-origin-when-cross-origin",
            }
        )
    return lxml_html.tostring(page, encoding="unicode")[5:-6]


def _group_prose_sections(page: lxml_html.HtmlElement) -> None:
    """Tell trafilatura when a body selector matches a section, not the whole story.

    Its first match can already contain enough prose to stop the search.
    Prefer a shared container for repeated paragraph blocks, keeping figures
    and headings between them. Never group separate articles or story cards.
    """
    for parent in page.xpath("//div | //section | //main | //article"):
        seen = set()
        for block in parent.iterchildren("div", "section"):
            classes = block.get("class", "").split()
            if not any(
                re.fullmatch(r"(?:article|post|story|entry)[-_](?:body|content|text)|text|prose", c, re.I)
                for c in classes
            ):
                continue
            if block.find("p") is None or block.xpath(".//h1 | .//h2/a | .//article"):
                continue
            key = (block.tag, frozenset(classes))
            if key in seen:
                if not parent.xpath(
                    "ancestor::article | ancestor-or-self::aside | ancestor-or-self::nav "
                    "| ancestor-or-self::footer | .//article"
                ):
                    parent.set("itemprop", "articleBody")
                break
            seen.add(key)


def extract_with_videos(source: str, *, favor_recall: bool = False) -> str:
    """Protect players and illustrated figures while trafilatura selects prose.

    Only markers inside the selected article survive; sidebar videos are never
    appended to an unrelated extraction. Tokens are per extraction, not supplied
    by a publisher, and are removed before storing or deriving spoken text.
    A figure travels with its caption; charts are rebuilt during sanitization.
    """
    page = lxml_html.document_fromstring(normalise_frames(source))
    _group_prose_sections(page)
    videos: dict[str, str] = {}
    for frame in page.xpath("//iframe | //svg[not(ancestor::svg)] | //figure[.//img]"):
        if page not in frame.iterancestors():
            continue  # A containing figure was already protected.
        frame = next(frame.iterancestors("figure"), frame)
        token = f"MAGPIEVIDEO{uuid4().hex}"
        tail = frame.tail
        frame.tail = None
        videos[token] = lxml_html.tostring(frame, encoding="unicode")
        # Chart descendants must not leak axis labels into the spoken prose.
        frame.clear()
        frame.tag = "p"
        frame.attrib.clear()
        frame.text = token
        frame.tail = tail
    images = {}
    for image in page.iter("img"):
        src = image.get("src", "")
        if image_format := inline_raster_format(src):
            # Keep base64 out of the prose extractor. Restore only images
            # that survived inside its selected body.
            token = f"https://magpie.invalid/image/{uuid4().hex}.{image_format.lower()}"
            image.set("src", token)
            images[token] = src
    result = (
        trafilatura.extract(
            page,
            output_format="html",
            favor_recall=favor_recall,
            include_comments=False,
            include_formatting=True,
            include_images=True,
            include_links=True,
            include_tables=True,
        )
        or ""
    )
    for token, video in videos.items():
        result = result.replace(f"<p>{token}</p>", video).replace(token, video)
    for token, src in images.items():
        result = result.replace(token, escape(src, quote=True))
    return result
