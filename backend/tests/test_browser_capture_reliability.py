"""Reduced publisher fixtures shared with the real WebKit capture tests."""

import base64
import json
import random
from io import BytesIO
from pathlib import Path
from xml.etree import ElementTree

import pytest
from lxml import html as lxml_html
from PIL import Image

from audioreader import saved
from audioreader.feeds import articles, extraction
from audioreader.feeds.graphics import static_svg
from audioreader.feeds.images import normalise_images
from audioreader.page_capture import (
    missing_prose,
    normalise_link_labels,
    publisher_body,
    social_title,
    substantial_paragraphs,
)
from audioreader.text import article_text

FIXTURES = Path(__file__).resolve().parents[2] / "ios/HearfulTests/BrowserCaptureFixtures"


def fixture(name):
    raw = (FIXTURES / f"{name}.html").read_text()
    url = lxml_html.fromstring(raw).xpath('//link[@rel="canonical"]/@href')[0]
    return raw, url


@pytest.mark.parametrize("browser", [False, True])
def test_split_publisher_keeps_every_paragraph_image_and_caption(browser):
    raw, url = fixture("canary-split")
    html, title = saved.extract(raw, url=url, browser=browser)
    assert title == "A better geothermal drill"
    page = lxml_html.fromstring(html)
    assert len(page.xpath(".//p")) == 16
    text = article_text(html)
    expected = [f"{section} paragraph {index}" for section in ["Opening", "Continuation"] for index in range(8)]
    assert all(phrase in text for phrase in expected)
    assert [text.index(phrase) for phrase in expected] == sorted(text.index(phrase) for phrase in expected)
    assert page.xpath(".//img/@src") == [
        "https://www.canarymedia.com/first.jpg",
        "https://www.canarymedia.com/second.jpg",
    ]
    assert "First photograph caption." in html and "Second photograph caption." in html
    assert "<h2>How the equipment works</h2>" in html and "<li>A useful list item</li>" in html
    assert not any(word in html for word in ["Unrelated", "Newsletter", "Author biography"])


@pytest.mark.parametrize("browser", [False, True])
def test_short_gallery_uses_the_post_instead_of_its_sponsor(browser):
    raw, url = fixture("short-gallery")
    html, _ = saved.extract(raw, url=url, browser=browser)
    assert html.count("<img") == 2
    assert "waterfront walkway" in html and "whole pier to themselves" in html
    assert "Sponsored" not in html and "Posted yesterday" not in html
    assert articles.sanitised(html) == html


def test_known_publisher_layout_changes_fail_instead_of_saving_page_chrome():
    raw, url = fixture("short-gallery")
    assert saved.extract(raw.replace('class="beat-content"', 'class="unknown"'), url=url)[0] == ""
    raw, url = fixture("canary-split")
    assert saved.extract(raw.replace("<main>", "<main></main><main>"), url=url)[0] == ""


def raster_source(image_format, size=(32, 16)):
    pixels = random.Random(2026).randbytes(size[0] * size[1] * 3)
    output = BytesIO()
    Image.frombytes("RGB", size, pixels).save(output, format=image_format)
    return f"data:image/{image_format.lower()};base64,{base64.b64encode(output.getvalue()).decode('ascii')}"


@pytest.mark.parametrize("browser", [False, True])
async def test_markdown_post_saves_text_and_embedded_images_in_source_order(client, monkeypatch, browser):
    url = "https://vitalik.eth.limo/general/2026/11/28/contra_scott_on_sura.html"
    sources = [raster_source("PNG", (480, 400))] * 3 + [raster_source("JPEG")] * 6
    raw = (
        (FIXTURES / "markdown-post.html")
        .read_text()
        .replace(
            '<img src="data:image/png;base64,INLINE_IMAGE_PAYLOAD" alt="Meter screen">',
            "".join(f'<img src="{src}" alt="Meter screen {index}">' for index, src in enumerate(sources)),
        )
    )

    async def fetch(*_args, **_kwargs):
        return raw.encode(), url

    monkeypatch.setattr(saved, "fetch_public_bytes", fetch)
    payload = {"url": url}
    if browser:
        body = publisher_body(lxml_html.document_fromstring(raw), url)
        envelope = (
            f'<html><head><title>A field survey in six parts</title><link rel="canonical" href="{url}">'
            f"</head><body>{body}</body></html>"
        )
        assert 2_000_000 < len(envelope.encode()) < 4_000_000
        payload.update(html=envelope, content_format="article")
    response = await client.post("/saved", json=payload)
    assert response.status_code == 200
    item = response.json()
    assert item["title"] == "A field survey in six parts"
    assert item["has_text"] and not item["capture_error"]
    prepared = await client.get(f"/episodes/{item['id']}/text")
    assert prepared.status_code == 200
    assert prepared.json()["text"].split("\n\n") == [
        "A field survey in six parts",
        "Opening note.",
        "The survey site",
        "The team started at the north bank, where the river bends below the footbridge "
        "and the water slows in summer.",
        "Caption beside the first reading.",
        "The equipment",
        "Calibrate the meter.",
        "Record the reading.",
        "The western bank",
        "A short quotation.",
        "The eastern bank",
        "The eastern bank was equally quiet, though the team found a stronger current "
        "where a tributary enters the river.",
        "Seasonal changes",
        "The autumn visit took place after heavy rain, making it possible "
        "to compare the earlier results with a higher flow.",
        "Final observations",
        "Closing note.",
        "Postscript.",
    ]
    html = prepared.json()["html"]
    images = lxml_html.fromstring(html).xpath(".//img")
    assert [image.get("src") for image in images] == sources
    assert [image.get("alt") for image in images] == [f"Meter screen {i}" for i in range(9)]
    assert html.index("Caption beside the first reading.") < html.index("<img") < html.index("The equipment")
    assert articles.sanitised(html) == html


def test_generic_article_retains_inline_raster_between_paragraphs():
    source = raster_source("PNG")
    before = "The opening paragraph describes the river and its surroundings. " * 6
    after = "The next paragraph explains how the water levels were measured. " * 6
    raw = f'<article><p>{before}</p><p><img src="{source}" alt="Water gauge"></p><p>{after}</p></article>'
    html, _ = saved.extract(raw, url="https://example.com/survey")
    assert lxml_html.fromstring(html).xpath(".//img/@src") == [source]
    assert html.index(before.strip()) < html.index("Water gauge") < html.index(after.strip())


def test_invalid_embedded_raster_sources_are_removed_without_losing_captions():
    wrong_format = raster_source("JPEG").replace("image/jpeg", "image/png")
    large = "data:image/png;base64," + "A" * 2_000_000
    for source in ("data:image/png;base64,AAAA", wrong_format, large):
        figure = f'<figure><img src="{source}" alt="Gauge"><figcaption>Caption.</figcaption></figure>'
        html = articles.sanitised(figure)
        assert "data:image/" not in html
        assert 'alt="Gauge"' in html and "Caption." in html


def test_generic_capture_rejects_missing_substantial_paragraphs(monkeypatch):
    paragraphs = [f"Paragraph {i}. " + "This is evidence about the main subject. " * 8 for i in range(3)]
    raw = (
        "<title>Reliable articles</title><article><h1>Reliable articles</h1>"
        + "".join(f"<p>{p}</p>" for p in paragraphs)
        + "</article>"
    )
    monkeypatch.setattr(extraction, "extract_with_videos", lambda *_args, **_kwargs: f"<p>{paragraphs[0]}</p>")
    assert saved.extract(raw)[0] == ""


@pytest.mark.parametrize("browser", [False, True])
def test_split_semantic_article_retains_every_paragraph_image_and_caption(browser):
    raw, url = fixture("split-semantic-article")
    body, title = saved.extract(raw, url=url, browser=browser)
    assert title == "A river survey across the seasons"
    page = lxml_html.fromstring(body)
    text = article_text(body)
    expected = [
        f"{section} paragraph {index}"
        for section, count in [("Opening", 5), ("Middle", 7), ("Closing", 4)]
        for index in range(count)
    ]
    assert all(text.count(phrase) == 1 for phrase in expected)
    assert [text.index(phrase) for phrase in expected] == sorted(text.index(phrase) for phrase in expected)
    assert len(page.xpath(".//p")) == 16
    assert page.xpath(".//img/@src") == ["https://images.example/river.jpg"]
    assert "The survey site in autumn." in body and "Remaining questions" in body
    assert "https://reports.example/study" in body
    assert not any(
        phrase in text
        for phrase in [
            "external",
            "Unrelated sidebar",
            "Publication footer",
            "Unrelated recommendation",
            "Publication navigation",
        ]
    )


def test_bounded_retry_preserves_real_prose_under_a_related_heading():
    raw, url = fixture("split-semantic-article")
    raw = raw.replace(
        "<h2>Remaining questions</h2>",
        "<section><h2>Related topics</h2><p>Intentional article subsection. "
        "Observers used this section to explain the connections between water quality and wildlife.</p></section>"
        "<h2>Remaining questions</h2>",
    )
    body, _ = saved.extract(raw, url=url)
    assert "Intentional article subsection." in body and "Closing paragraph 3" in body
    assert "Unrelated recommendation" not in body


def test_bounded_retry_still_rejects_truncated_extraction(monkeypatch):
    raw, url = fixture("split-semantic-article")
    first = lxml_html.fromstring(raw).xpath("//article//p")[0]
    monkeypatch.setattr(
        extraction, "extract_with_videos", lambda *_args, **_kwargs: lxml_html.tostring(first, encoding="unicode")
    )
    assert saved.extract(raw, url=url)[0] == ""


@pytest.mark.parametrize("link_only", [False, True])
async def test_split_article_save_and_prepared_text_keep_the_complete_capture(client, monkeypatch, link_only):
    raw, url = fixture("split-semantic-article")

    async def fetch(*_args, **_kwargs):
        return raw.encode(), url

    monkeypatch.setattr(saved, "fetch_public_bytes", fetch)
    response = await client.post("/saved", json={"url": url, **({} if link_only else {"html": raw})})
    assert response.status_code == 200
    item = response.json()
    assert item["has_text"] and item["content_id"] and not item["capture_error"]
    prepared = await client.get(f"/episodes/{item['id']}/text", params={"content_id": item["content_id"]})
    assert prepared.status_code == 200
    body = prepared.json()
    for section, count in [("Opening", 5), ("Middle", 7), ("Closing", 4)]:
        for index in range(count):
            assert body["text"].count(f"{section} paragraph {index}") == 1
    assert "The survey site in autumn." in body["html"]
    assert "https://images.example/river.jpg" in body["html"]
    assert "external" not in body["text"]


@pytest.mark.parametrize("label_class", ["visually-hidden", "sr-only", "screen-reader-text"])
def test_accessibility_annotations_are_not_prose_but_sole_link_labels_survive(label_class):
    page = lxml_html.fromstring(
        f'<article><p>Read <a href="/report">the report<span class="{label_class}">, external</span></a>.</p>'
        f'<p><a href="/next"><span class="{label_class}">Next chapter</span></a></p>'
        f'<p><span class="{label_class}">Accessible story text</span></p></article>'
    )
    normalise_link_labels(page)
    assert "external" not in page.text_content()
    assert "Next chapter" in page.text_content() and "Accessible story text" in page.text_content()


@pytest.mark.parametrize("browser", [False, True])
def test_explicitly_free_nation_article_survives_conflicting_schema(browser):
    raw, url = fixture("article-with-deck-and-poetry")
    html, _ = saved.extract(raw, url=url, browser=browser)
    for phrase in [
        "Opening body paragraph",
        "Closing body paragraph",
        "First verse begins",
        "The last line brings us home",
    ]:
        assert phrase in html


@pytest.mark.parametrize("tags", ["Free", "no-paywall-preview", "Books &amp; the Arts"])
def test_nation_paid_metadata_still_rejects_articles_without_the_exact_free_tag(tags):
    raw, url = fixture("article-with-deck-and-poetry")
    raw = raw.replace("Books &amp; the Arts,Free,no-paywall", tags)
    assert saved.extract(raw, url=url)[0] == ""


def test_nation_free_tag_does_not_override_other_publishers_or_an_interstitial():
    raw, _ = fixture("article-with-deck-and-poetry")
    assert saved.extract(raw, url="https://example.com/article")[0] == ""
    page = lxml_html.document_fromstring(raw)
    article = page.xpath("//article")[0]
    article.clear()
    article.append(lxml_html.fromstring("<p>Subscribe to continue reading. Already a subscriber?</p>"))
    assert (
        saved.extract(lxml_html.tostring(page, encoding="unicode"), url="https://www.thenation.com/article/")[0] == ""
    )


def test_prose_completeness_ignores_decks_cards_and_poetry_whitespace_but_not_missing_lines():
    raw, _ = fixture("article-with-deck-and-poetry")
    page = lxml_html.document_fromstring(raw)
    evidence = substantial_paragraphs(page.xpath("//article"))
    assert len(evidence) == 5
    assert not any("Introductory deck" in p or "Recommended story" in p for p in evidence)
    for node in page.xpath('//div[@class="article-title__dek"] | //section[@class="collections"]'):
        node.drop_tree()
    for node in page.iter("br"):
        node.tail = " " + (node.tail or "")
    assert not missing_prose(evidence, lxml_html.tostring(page, encoding="unicode"))
    for node in page.xpath("//blockquote"):
        node.drop_tree()
    assert missing_prose(evidence, lxml_html.tostring(page, encoding="unicode"))


def test_generic_short_sponsor_is_not_a_successful_article(monkeypatch):
    monkeypatch.setattr(
        extraction, "extract_with_videos", lambda *_args, **_kwargs: "<p>Sponsored by: A promotion</p><p>Today</p>"
    )
    assert saved.extract("<html><body>Page chrome</body></html>")[0] == ""


def test_chart_extraction_keeps_images_without_axis_labels_in_speech():
    raw, url = fixture("inline-charts")
    html, _ = saved.extract(raw, url=url)
    page = lxml_html.fromstring(html)
    assert len(page.xpath(".//img")) == 4
    assert page.xpath(".//img/@alt") == [f"Benchmark chart {i}" for i in range(4)]
    for src in page.xpath(".//img/@src"):
        svg = ElementTree.fromstring(base64.b64decode(src.split(",", 1)[1]))
        assert svg.get("viewBox") == "0 0 640 420"
        assert svg.get("width") == "640" and svg.get("height") == "420"
        assert svg.findall("{http://www.w3.org/2000/svg}circle")
    text = article_text(html)
    assert "Chart axis label" not in text and "Provider detail" not in text
    assert "Caption 3" in text and "final conclusion" in text
    assert articles.sanitised(html) == html


@pytest.mark.parametrize("as_image", [False, True])
def test_static_svg_is_rebuilt_without_active_content_or_external_resources(as_image):
    svg = """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 50" onload="alert(1)" aria-label="A chart">
    <script>alert(1)</script><style>text { fill: url(https://evil.example/a); }</style>
    <foreignObject><div xmlns="http://www.w3.org/1999/xhtml">Untrusted HTML</div></foreignObject>
    <image href="https://evil.example/pixel"/><use href="https://evil.example/shape#id"/>
    <a href="javascript:alert(1)"><text>Bad link</text></a>
    <rect width="50" height="20" fill="url(https://evil.example/a)" style="stroke:red;filter:url(#x)"/>
    <text x="5" y="10">A safe label<animate attributeName="x" to="50"/></text></svg>"""
    source = f'<img src="data:image/svg+xml;base64,{base64.b64encode(svg.encode()).decode()}">' if as_image else svg
    clean = articles.sanitised(source)
    image = lxml_html.fromstring(clean)
    decoded = base64.b64decode(image.get("src").split(",", 1)[1]).decode()
    assert "A safe label" in decoded and 'stroke="red"' in decoded
    assert not any(
        value in decoded
        for value in [
            "evil.example",
            "script",
            "foreignObject",
            "animate",
            "onload",
            "filter",
            "href",
            "Bad link",
            "Untrusted",
        ]
    )
    assert articles.sanitised(clean) == clean


@pytest.mark.parametrize("data", ["not base64", base64.b64encode(b"<html>Bad</html>").decode(), "A" * 270001])
def test_malformed_or_oversized_chart_data_is_not_accepted(data):
    assert "data:" not in articles.sanitised(f'<p>Prose</p><img src="data:image/svg+xml;base64,{data}">')


def test_arbitrary_data_urls_and_other_html_remain_sanitized():
    clean = articles.sanitised(
        '<svg><circle r="2"/></svg><a href="data:text/html,evil">Link</a>'
        '<img src="data:text/html,evil"><script>bad()</script>'
    )
    assert "data:text" not in clean and "bad()" not in clean
    assert "data:image/svg+xml;base64," in clean


def test_svg_external_entities_are_never_resolved():
    data = (
        b'<!DOCTYPE svg [<!ENTITY private SYSTEM "file:///etc/passwd">]>'
        b'<svg xmlns="http://www.w3.org/2000/svg"><text>&private;</text><circle r="2"/></svg>'
    )
    clean = articles.sanitised(f'<img src="data:image/svg+xml;base64,{base64.b64encode(data).decode()}">')
    decoded = base64.b64decode(lxml_html.fromstring(clean).get("src").split(",", 1)[1])
    assert b"private" not in decoded and b"passwd" not in decoded and b"DOCTYPE" not in decoded


def test_svg_complexity_is_bounded():
    svg = lxml_html.fromstring("<svg>" + '<circle r="1"/>' * 5001 + "</svg>")
    assert static_svg(svg) is None


def test_svg_unknown_namespaces_do_not_escape_the_allowlist_or_crash_capture():
    clean = articles.sanitised('<svg><evil:rect onload="bad()"/><circle r="2"/></svg>')
    decoded = base64.b64decode(lxml_html.fromstring(clean).get("src").split(",", 1)[1])
    assert b"evil" not in decoded and b"bad()" not in decoded


def test_rendering_fixture_uses_the_current_sanitized_chart_representation():
    raw, _ = fixture("inline-charts")
    chart = lxml_html.fromstring(raw).xpath("//svg")[0]
    expected = lxml_html.fromstring(articles.sanitised(lxml_html.tostring(chart, encoding="unicode")))
    actual = lxml_html.fromstring((FIXTURES / "static-chart.html").read_text()).xpath("//img")[0]
    assert actual.get("src") == expected.get("src")
    assert actual.get("alt") == expected.get("alt")


def test_generic_short_illustrated_article_preserves_its_image():
    raw = """<html><head><title>Birds on a pier</title><link rel="canonical" href="https://example.com/birds">
    <meta property="og:type" content="article"></head><body><article><h1>Birds on a pier</h1>
    <figure><img src="/birds.jpg" alt="Birds"></figure>
    <p>The pier has become a gathering place for birds while it is closed for repairs.</p></article></body></html>"""
    html, _ = saved.extract(raw, url="https://example.com/birds")
    assert "https://example.com/birds.jpg" in html and "gathering place" in html


def test_real_social_article_heading_is_preserved():
    text = "The full explanation of this topic is useful to readers. " * 20
    raw = f"""<html><head><title>Writer on X: &quot;Body opening here&quot; / X</title></head>
    <body><article><div data-testid="twitterArticleTitle">An authored headline</div>
    <p>{text}</p></article></body></html>"""
    _, title = saved.extract(raw, url="https://x.com/writer/status/123")
    assert title == "An authored headline"


def test_responsive_lazy_and_picture_images_are_resolved_before_extraction():
    page = lxml_html.fromstring("""<html><head><base href="https://cdn.example/assets/"></head><body>
    <img src="data:image/gif;base64,AAAA" data-src="lazy.jpg">
    <img src="small.jpg" srcset="medium.jpg?crop=1,2 640w, large.jpg 1280w">
    <picture><source srcset="picture.jpg 2x"><img alt="Picture"></picture>
    <img src="fallback.jpg" data-src="javascript:alert(1)">
    </body></html>""")
    normalise_images(page, "https://example.com/story")
    assert page.xpath("//img/@src") == [
        f"https://cdn.example/assets/{name}" for name in ["lazy.jpg", "large.jpg", "picture.jpg", "fallback.jpg"]
    ]
    assert not page.xpath("//img/@srcset | //img/@data-src")


@pytest.mark.parametrize("case", json.loads((FIXTURES / "social-titles.json").read_text()))
def test_social_title_policy(case):
    assert social_title(case["url"], case["title"], case["text"], case.get("headline")) == case["expected"]


async def test_saving_long_social_post_compacts_title_without_shortening_body(client):
    text = "A small discovery. " + "Detailed observations about the whole story. " * 40
    raw = (
        f"<html><head><title>Writer on X: &quot;{text}&quot; / X</title></head>"
        f"<body><article><p>{text}</p></article></body></html>"
    )
    response = await client.post(
        "/saved", json={"url": "https://x.com/writer/status/123", "title": "Unhelpful supplied title", "html": raw}
    )
    assert response.status_code == 200
    item = response.json()
    assert item["title"] == "@writer: A small discovery."
    stored = (await client.get(f"/episodes/{item['id']}/text")).json()
    assert stored["text"].count("Detailed observations") == 40


@pytest.mark.parametrize("name", ["canary-split", "short-gallery", "inline-charts"])
async def test_article_envelopes_survive_storage_and_replay(client, name):
    raw, url = fixture(name)
    page = lxml_html.fromstring(raw)
    title = page.xpath("//title/text()")[0]
    body = publisher_body(page, url)
    if body is None:
        body = lxml_html.tostring(page.xpath("//article")[0], encoding="unicode")
    envelope = (
        f'<html><head><title>{title}</title><link rel="canonical" href="{url}"></head><body>{body}</body></html>'
    )
    payload = {"url": url, "html": envelope, "content_format": "article"}
    first = (await client.post("/saved", json=payload)).json()
    assert first["has_text"] and not first["capture_error"]
    content = (await client.get(f"/episodes/{first['id']}/text")).json()
    assert content["html"].count("<img") == (4 if name == "inline-charts" else 2)
    again = (await client.post("/saved/replace", json=payload)).json()
    assert first["content_id"] == again["content_id"]


def test_sidebar_inside_article_is_not_missing_body_evidence():
    raw = (FIXTURES / "article-with-sidebar.html").read_text()
    html, _ = saved.extract(raw, browser=True, url="https://example.com/article-with-sidebar")
    assert "Opening body paragraph" in html
    assert "Closing body paragraph" in html
    assert "Promoted podcast" not in html


@pytest.mark.parametrize("tag", ["article", "main"])
def test_missing_prose_retries_within_one_story(monkeypatch, tag):
    opening = "A river changes course every year. " * 12
    closing = "The final survey documented more than fifty changes. " * 7
    raw = f"""<body><nav>Unrelated navigation</nav><{tag}><div><p>{opening}</p></div>
        <aside><p>Sidebar promotion</p></aside><div><p>{closing}</p></div></{tag}></body>"""
    original = extraction.extract_with_videos

    def truncate_first_pass(source, *, favor_recall=False):
        if not favor_recall:
            return f"<p>{opening}</p>"
        assert "Unrelated navigation" not in source and "Sidebar promotion" not in source
        return original(source, favor_recall=True)

    monkeypatch.setattr(extraction, "extract_with_videos", truncate_first_pass)
    html, _ = saved.extract(raw)
    assert opening.strip() in html and closing.strip() in html


def test_long_subscription_cutoff_rejected_even_if_extractor_drops_prompt(monkeypatch):
    opening = "The river was surveyed in early spring. " * 32
    raw = f"<article><p>{opening}</p><p>Sign in to read the full article.</p></article>"
    monkeypatch.setattr(extraction, "extract_with_videos", lambda *_args, **_kwargs: f"<p>{opening}</p>")
    assert saved.extract(raw)[0] == ""


@pytest.mark.parametrize("browser", [False, True])
def test_works_in_progress_keeps_prose_around_reference_button(browser):
    opening = "The first railway suburbs appeared outside the city. " * 8
    raw = f"""<main><article><div class="single-article__article-content">
        <p>{opening}</p>
        <section class="newsletter-signup newsletter-signup--article">Join our newsletter</section>
        <p>Here is the theory.<sup class="article-reference"><button>1</button></sup> Towns grew. {opening}</p>
        <p>Closing argument.</p>
        </div></article><aside>Print subscription</aside></main>"""
    html, _ = saved.extract(raw, url="https://worksinprogress.co/issue/green-belts/", browser=browser)
    assert article_text(html) == (
        f"{opening.strip()}\n\nHere is the theory. Towns grew. {opening.strip()}\n\nClosing argument."
    )


@pytest.mark.parametrize(
    "marker",
    [
        "<sup><button>1</button></sup>",
        '<sup><a href="#citation-9">[9]</a></sup>',
        '<a href="#fn:2">2</a>',
        '<a role="doc-noteref" href="#other">†</a>',
        '<span class="footnote-ref">³</span>',
        '<a href="#cite_note-book-3">[3]</a>',
    ],
)
def test_generic_retry_ignores_only_note_controls(monkeypatch, marker):
    opening = "Railways changed the shape of the city. " * 10
    closing = "The final sentence must survive."
    raw = f"<article><p>{opening}{marker} {closing}</p></article>"
    calls = []

    def strip_controls(source, *, favor_recall=False):
        calls.append(source)
        return f"<p>{opening} {closing}</p>"

    monkeypatch.setattr(extraction, "extract_with_videos", strip_controls)
    html, _ = saved.extract(raw, url="https://example.org/story")
    assert closing in html
    assert len(calls) == 2 and marker not in calls[-1]


@pytest.mark.parametrize(
    "lost", ["<sup>2</sup>", '<a href="#chapter">3</a>', '<span class="footnote">More prose</span>', "important words"]
)
def test_note_retry_still_rejects_missing_content(monkeypatch, lost):
    opening = "The survey recorded the area in square metres. " * 9
    raw = f"<article><p>{opening}<sup><button>1</button></sup> m{lost} in total.</p></article>"
    monkeypatch.setattr(extraction, "extract_with_videos", lambda *args, **kwargs: f"<p>{opening} m in total.</p>")
    assert saved.extract(raw)[0] == ""


@pytest.mark.parametrize("root", ["article", "main"])
def test_generic_footnote_button_with_real_extractor(root):
    opening = "The railway connected the villages to the city. " * 9
    raw = f"""<{root}><p>{opening}A new route opened.<sup><button>1</button></sup> More lines followed.</p>
        <p>The station is still there today.</p></{root}>"""
    html, _ = saved.extract(raw, url="https://example.org/railways")
    assert (
        article_text(html) == f"{opening}A new route opened. More lines followed.\n\nThe station is still there today."
    )
