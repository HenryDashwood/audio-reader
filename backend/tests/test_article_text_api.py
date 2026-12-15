"""GET /episodes/{id}/text: the reading path for written articles."""

import pytest
from sqlalchemy import select

from audioreader.feeds import articles
from audioreader.models import ArticleContent, Episode, Feed, PlaybackPosition, SavedArticle, User, utcnow
from audioreader.ratelimit import SlidingWindow
from audioreader.routers import feeds

FEED_URL = "https://example.com/feed.xml"

ARTICLE_PAGE = b"""
<html><head><title>Why sewers made cities possible</title></head><body>
<article>
<h1>Why sewers made cities possible</h1>
<p>For most of history, cities were death traps. The concentration of people
brought a concentration of waste, and with it cholera, typhoid and dysentery
on a scale the countryside never knew.</p>
<p>The Victorian sewer changed that arithmetic completely. Once waste could be
carried away faster than it accumulated, the city stopped killing its
inhabitants faster than it attracted them, and urban growth became compounding
rather than self-limiting.</p>
<p>This essay traces how that happened, and why it took so long.</p>
</article>
</body></html>
"""


async def subscribe(client, respx_mock, xml: bytes, url: str = FEED_URL):
    respx_mock.get(url).respond(content=xml, content_type="application/rss+xml")
    return await client.post("/feeds", json={"url": url})


class TestHasText:
    async def test_article_episodes_are_marked_readable(self, client, respx_mock, article_xml):
        feed_id = (await subscribe(client, respx_mock, article_xml)).json()["id"]
        episodes = (await client.get(f"/feeds/{feed_id}/episodes")).json()
        assert all(e["audio_url"] is None for e in episodes)
        assert all(e["has_text"] is True for e in episodes)

    async def test_teasers_do_not_pretend_to_be_the_whole_article(self, client, respx_mock, article_xml):
        feed_id = (await subscribe(client, respx_mock, article_xml)).json()["id"]
        episodes = (await client.get(f"/feeds/{feed_id}/episodes")).json()

        assert all(e["word_count"] is None for e in episodes)

    async def test_full_feed_articles_carry_a_word_count(self, client, respx_mock, article_xml, monkeypatch):
        monkeypatch.setattr(articles, "FULL_TEXT_THRESHOLD", 10)
        feed_id = (await subscribe(client, respx_mock, article_xml)).json()["id"]
        episodes = (await client.get(f"/feeds/{feed_id}/episodes")).json()

        assert episodes[0]["word_count"] == 8

    def test_a_cached_feed_fallback_does_not_claim_to_be_the_article(self):
        episode = Episode(
            guid="teaser-1",
            title="A linked article",
            link="https://example.com/article",
            description="<p>A short introduction.</p>",
            article_text="A short introduction.",
            article_html="<p>A short introduction.</p>",
        )

        assert articles.known_word_count(episode) is None


class TestEpisodeText:
    async def test_full_feed_content_is_used_without_fetching(self, client, respx_mock, article_xml, monkeypatch):
        # Below the threshold the endpoint would try the page; a Substack-style
        # feed with the whole article inline must never need the network.
        monkeypatch.setattr(articles, "FULL_TEXT_THRESHOLD", 10)
        feed_id = (await subscribe(client, respx_mock, article_xml)).json()["id"]
        episode = (await client.get(f"/feeds/{feed_id}/episodes")).json()[0]

        response = await client.get(f"/episodes/{episode['id']}/text")

        assert response.status_code == 200
        body = response.json()
        assert body["title"] == "Why sewers made cities possible"
        assert "For most of history, cities were death traps" in body["text"]
        assert body["word_count"] == len(body["text"].split())

    async def test_teaser_feeds_fall_back_to_the_article_page(self, client, respx_mock, article_xml):
        feed_id = (await subscribe(client, respx_mock, article_xml)).json()["id"]
        episode = (await client.get(f"/feeds/{feed_id}/episodes")).json()[0]
        page = respx_mock.get("https://notesonprogress.example.com/p/sewers").respond(
            content=ARTICLE_PAGE, content_type="text/html"
        )

        response = await client.get(f"/episodes/{episode['id']}/text")

        assert response.status_code == 200
        assert page.call_count == 1
        text = response.json()["text"]
        assert "Victorian sewer" in text
        # Paragraphs arrive separated by blank lines for the app to chunk on.
        assert "\n\n" in text

    async def test_text_is_cached_after_first_read(self, client, respx_mock, article_xml):
        feed_id = (await subscribe(client, respx_mock, article_xml)).json()["id"]
        episode = (await client.get(f"/feeds/{feed_id}/episodes")).json()[0]
        page = respx_mock.get("https://notesonprogress.example.com/p/sewers").respond(
            content=ARTICLE_PAGE, content_type="text/html"
        )

        first = (await client.get(f"/episodes/{episode['id']}/text")).json()["text"]
        second = (await client.get(f"/episodes/{episode['id']}/text")).json()["text"]

        assert first == second
        assert page.call_count == 1

    @pytest.mark.parametrize("section_class", ["text", "article-body", "post-content"])
    async def test_split_sections_repair_old_page_cache_and_keep_bookmark(
        self, client, session, user, respx_mock, section_class
    ):
        opening = "<p>" + "The first chapter explains how the city grew. " * 18 + "</p>"
        old = articles.article_text(opening)
        episode = Episode(
            guid="chapters",
            title="Chapters",
            link="https://example.com/chapters",
            description="Brief introduction.",
            article_text=old,
            article_html=opening,
        )
        session.add(Feed(url=FEED_URL, title="Essays", episodes=[episode]))
        await session.flush()
        position = PlaybackPosition(
            user_id=user.id,
            episode_id=episode.id,
            position_seconds=8,
            article_text_version=articles.text_version(old),
            article_offset_utf16=12,
        )
        session.add(position)
        await session.commit()
        page = respx_mock.get(episode.link).respond(
            text=f"""
            <main><div class="chapters">
            <div class="{section_class}">{opening}</div>
            <aside class="newsletter"><p>Sign up for news</p></aside><hr>
            <div class="{section_class}"><p>The second chapter traces the epidemic.</p></div>
            <div class="{section_class}"><p>Finally the city built its sewers.</p></div>
            </div><footer><p>Other essays to read</p></footer></main>"""
        )
        path = f"/episodes/{episode.id}/text"
        body = (await client.get(path)).json()
        assert (
            body["text"] == old + "\n\nThe second chapter traces the epidemic.\n\nFinally the city built its sewers."
        )
        assert "Finally the city" in body["html"]
        assert body["word_count"] == len(body["text"].split())
        assert body["article_progress"]["bookmark"] == {
            "text_version": articles.text_version(body["text"]),
            "offset_utf16": 12,
        }
        assert (await client.get(path)).json()["text"] == body["text"]
        assert page.call_count == 1
        await session.refresh(position)
        assert position.position_seconds == 8

    @pytest.mark.parametrize("status", [404, 204])
    async def test_old_page_cache_survives_failure_and_unrelated_rewrite(self, session, respx_mock, status):
        episode = Episode(
            guid="cached",
            title="Cached",
            link="https://example.com/cached",
            article_text="The original.",
            article_html="<p>The original.</p>",
        )
        session.add(Feed(url=FEED_URL, title="Essays", episodes=[episode]))
        await session.commit()
        page = respx_mock.get(episode.link).respond(status_code=status)
        original = ("The original.", "<p>The original.</p>")
        assert await articles.content_for(session, episode) == original
        assert episode.article_extraction_version is None
        page.respond(content=ARTICLE_PAGE, content_type="text/html")
        assert await articles.content_for(session, episode) == original
        assert await articles.content_for(session, episode) == original
        assert page.call_count == 2

    async def test_an_extracted_article_reports_its_full_word_count(self, client, respx_mock, article_xml):
        feed_id = (await subscribe(client, respx_mock, article_xml)).json()["id"]
        episode = (await client.get(f"/feeds/{feed_id}/episodes")).json()[0]
        respx_mock.get("https://notesonprogress.example.com/p/sewers").respond(
            content=ARTICLE_PAGE, content_type="text/html"
        )

        article = (await client.get(f"/episodes/{episode['id']}/text")).json()
        refreshed = (await client.get(f"/episodes/{episode['id']}")).json()

        assert article["word_count"] == len(article["text"].split())
        assert refreshed["word_count"] == article["word_count"]

    async def test_unreachable_page_reads_but_does_not_cache_the_feed_content(
        self, client, session, respx_mock, article_xml
    ):
        feed_id = (await subscribe(client, respx_mock, article_xml)).json()["id"]
        episode = (await client.get(f"/feeds/{feed_id}/episodes")).json()[0]
        page = respx_mock.get("https://notesonprogress.example.com/p/sewers").respond(status_code=500)

        first = await client.get(f"/episodes/{episode['id']}/text")
        second = await client.get(f"/episodes/{episode['id']}/text")
        stored = await session.get(Episode, episode["id"])

        assert first.status_code == second.status_code == 200
        assert "For most of history" in first.json()["text"]
        assert first.json()["word_count"] is None
        assert page.call_count == 2
        assert stored.article_text is None
        assert stored.article_html is None

    async def test_a_cached_feed_fallback_is_retried_and_healed(self, client, session, respx_mock):
        teaser_html = articles.sanitised(
            '<p>A short introduction.</p><p><a href="https://old.example.com/p/one">Continue reading</a></p>'
        )
        feed = Feed(url="https://old.example.com/feed", title="Old")
        feed.episodes.append(
            Episode(
                guid="old-teaser-1",
                title="A recovered article",
                link="https://old.example.com/p/one",
                description=teaser_html,
                article_text=articles.article_text(teaser_html),
                # The first article-reader release cached speech before the
                # companion HTML column existed.
                article_html=None,
            )
        )
        session.add(feed)
        await session.commit()
        episode = feed.episodes[0]
        page = respx_mock.get(episode.link).respond(content=ARTICLE_PAGE, content_type="text/html")

        first = (await client.get(f"/episodes/{episode.id}/text")).json()
        second = (await client.get(f"/episodes/{episode.id}/text")).json()
        await session.refresh(episode)

        assert "Victorian sewer" in first["text"]
        assert second["text"] == first["text"]
        assert page.call_count == 1
        assert episode.article_text == first["text"]
        assert episode.article_html is not None
        assert "Victorian sewer" in episode.article_html

    async def test_unknown_episode_is_404(self, client):
        assert (await client.get("/episodes/9999/text")).status_code == 404

    async def test_episode_with_nothing_to_read_is_422_with_spoken_error(self, client, session):
        feed = Feed(url="https://bare.example.com/feed", title="Bare")
        feed.episodes.append(Episode(guid="bare-1", title="Silent"))
        session.add(feed)
        await session.commit()
        episode = await session.scalar(select(Episode).where(Episode.guid == "bare-1"))

        response = await client.get(f"/episodes/{episode.id}/text")

        assert response.status_code == 422
        assert "spoken_response" in response.json()["detail"]


#: A feed that ships the whole article inline, with the markup a reader wants:
#: a heading, emphasis, a link and a picture, none of which reach speech.
RICH_FEED = b"""<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/">
  <channel>
    <title>Rich</title>
    <link>https://rich.example.com</link>
    <item>
      <title>An illustrated piece</title>
      <guid isPermaLink="true">https://rich.example.com/p/one</guid>
      <link>https://rich.example.com/p/one</link>
      <content:encoded><![CDATA[<h2>A heading</h2>
        <p>Prose with <strong>emphasis</strong> and a
        <a href="/elsewhere" onclick="steal()">link</a>.</p>
        <figure><img src="/pictures/one.png" alt="A picture"><figcaption>A caption</figcaption></figure>
        <script>steal()</script>
        <iframe src="https://tracker.example.com"></iframe>]]></content:encoded>
    </item>
  </channel>
</rss>
"""


#: A feed whose article is half maths, written as TeX between dollar signs.
MATHS_FEED = b"""<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/">
  <channel>
    <title>Workings</title>
    <link>https://maths.example.com</link>
    <item>
      <title>An intuition for attention</title>
      <guid isPermaLink="true">https://maths.example.com/p/one</guid>
      <link>https://maths.example.com/p/one</link>
      <content:encoded><![CDATA[<p>The formula for self-attention is:</p>
        <p>$$ \\text{softmax}(\\frac{QK^T}{\\sqrt{d_k}})V $$</p>
        <p>Imagine the embedding size $d$ is 4.</p>]]></content:encoded>
    </item>
  </channel>
</rss>
"""


class TestArticleHtml:
    async def test_markup_survives_for_the_reader(self, client, respx_mock, monkeypatch):
        monkeypatch.setattr(articles, "FULL_TEXT_THRESHOLD", 10)
        feed_id = (await subscribe(client, respx_mock, RICH_FEED, "https://rich.example.com/feed.xml")).json()["id"]
        episode = (await client.get(f"/feeds/{feed_id}/episodes")).json()[0]

        html = (await client.get(f"/episodes/{episode['id']}/text")).json()["html"]

        assert "<h2>A heading</h2>" in html
        assert "<strong>emphasis</strong>" in html
        assert "<img" in html and 'src="/pictures/one.png"' in html
        # Relative, as the feed wrote it — the app renders against the
        # article's own URL as base, which is what resolves it.
        assert 'href="/elsewhere"' in html

    async def test_scripts_and_frames_are_stripped(self, client, respx_mock, monkeypatch):
        # This markup is rendered in a web view. Whatever a blog serves, what
        # reaches the phone is structure and prose.
        monkeypatch.setattr(articles, "FULL_TEXT_THRESHOLD", 10)
        feed_id = (await subscribe(client, respx_mock, RICH_FEED, "https://rich.example.com/feed.xml")).json()["id"]
        episode = (await client.get(f"/feeds/{feed_id}/episodes")).json()[0]

        html = (await client.get(f"/episodes/{episode['id']}/text")).json()["html"]

        assert "<script" not in html
        assert "<iframe" not in html
        assert "onclick" not in html
        assert "steal()" not in html

    async def test_the_spoken_text_is_unchanged_by_the_markup(self, client, respx_mock, monkeypatch):
        monkeypatch.setattr(articles, "FULL_TEXT_THRESHOLD", 10)
        feed_id = (await subscribe(client, respx_mock, RICH_FEED, "https://rich.example.com/feed.xml")).json()["id"]
        episode = (await client.get(f"/feeds/{feed_id}/episodes")).json()[0]

        text = (await client.get(f"/episodes/{episode['id']}/text")).json()["text"]

        assert "<" not in text
        assert "A heading" in text
        assert "Prose with emphasis" in text
        assert "link." in text

    async def test_maths_reaches_the_reader_as_mathml(self, client, respx_mock, monkeypatch):
        # A blog writes its formulas as TeX and leaves the drawing to a script
        # in the page, which a reader never runs. Set here instead, so what
        # arrives is an equation rather than the recipe for one.
        monkeypatch.setattr(articles, "FULL_TEXT_THRESHOLD", 10)
        feed_id = (await subscribe(client, respx_mock, MATHS_FEED, "https://maths.example.com/feed.xml")).json()["id"]
        episode = (await client.get(f"/feeds/{feed_id}/episodes")).json()[0]

        html = (await client.get(f"/episodes/{episode['id']}/text")).json()["html"]

        assert "$" not in html
        assert '<math xmlns="http://www.w3.org/1998/Math/MathML" display="block">' in html
        assert "<mfrac>" in html
        # And the one inline in the sentence stays inline.
        assert 'display="inline"' in html

    async def test_cached_wordpress_maths_is_fixed_without_rewriting_saved_text(self, client, session):
        stored_html = r"<p>A new field, $latex \mathbb{Q}$($latex \sqrt{2}$).</p>"
        stored_text = r"A new field, $latex \mathbb{Q}$($latex \sqrt{2}$)."
        episode = Episode(
            guid="quanta-maths",
            article_extraction_version=articles.PAGE_EXTRACTION_VERSION,
            title="Number fields",
            link="https://example.com/number-fields",
            article_html=stored_html,
            article_text=stored_text,
        )
        session.add(Feed(url="https://example.com/maths-feed", title="Maths", episodes=[episode]))
        await session.commit()

        response = await client.get(f"/episodes/{episode.id}/text")

        assert response.status_code == 200
        body = response.json()
        assert body["html"] == articles.rendered(r"<p>A new field, \(\mathbb{Q}\)(\(\sqrt{2}\)).</p>")
        assert body["text"] == stored_text
        await session.refresh(episode)
        assert episode.article_html == stored_html
        assert episode.article_text == stored_text

    async def test_html_is_cached_with_the_text(self, client, respx_mock, article_xml):
        # One fetch between reading and listening, not one each.
        feed_id = (await subscribe(client, respx_mock, article_xml)).json()["id"]
        episode = (await client.get(f"/feeds/{feed_id}/episodes")).json()[0]
        page = respx_mock.get("https://notesonprogress.example.com/p/sewers").respond(
            content=ARTICLE_PAGE, content_type="text/html"
        )

        first = (await client.get(f"/episodes/{episode['id']}/text")).json()
        second = (await client.get(f"/episodes/{episode['id']}/text")).json()

        assert page.call_count == 1
        assert first["html"] == second["html"]
        assert "<p>" in first["html"]

    async def test_an_article_read_before_the_column_existed_keeps_its_text(self, client, session, monkeypatch):
        monkeypatch.setattr(articles, "FULL_TEXT_THRESHOLD", 10)
        # Rows cached by an older version have text and no HTML. The text must
        # survive verbatim: the player's timeline is estimated from it, and a
        # re-extraction that shifted it would move saved positions.
        feed = Feed(url="https://old.example.com/feed", title="Old")
        feed.episodes.append(
            Episode(
                guid="old-1",
                title="Read last year",
                link="https://old.example.com/p/one",
                content_html="<p>Some words that were extracted long ago.</p>",
                article_text="Words as they were first extracted.",
            )
        )
        session.add(feed)
        await session.commit()
        episode = await session.scalar(select(Episode).where(Episode.guid == "old-1"))

        body = (await client.get(f"/episodes/{episode.id}/text")).json()

        assert body["text"] == "Words as they were first extracted."
        assert "<p>" in body["html"]


@pytest.mark.parametrize("source", ["browser", "pdf"])
async def test_saved_downloads_are_independent_of_publication_budget(
    client, session, user, make_client, monkeypatch, source
):
    episode = Episode(guid=f"private-{source}", title="Saved document")
    session.add(episode)
    await session.flush()
    content = ArticleContent(
        episode_id=episode.id,
        owner_user_id=user.id,
        title=episode.title,
        text="Already prepared words.",
        html="<p>Already prepared words.</p>",
        digest=f"digest-{source}",
        source=source,
    )
    session.add(content)
    await session.flush()
    session.add(SavedArticle(user_id=user.id, episode_id=episode.id, content_id=content.id, saved_at=utcnow()))
    await session.commit()
    monkeypatch.setattr(feeds, "_feed_operation_limit", SlidingWindow(limit=1, window_seconds=60))

    async def no_publication(*args):
        return None

    monkeypatch.setattr(feeds, "find_feed_by_name", no_publication)
    path = f"/episodes/{episode.id}/text?content_id={content.id}"
    for _ in range(25):
        response = await client.get(path)
        assert response.status_code == 200
        assert response.json()["text"] == content.text
    # Downloads neither consume the lookup allowance nor depend on it.
    assert (await client.post("/search/publications", json={"query": "Example"})).status_code == 200
    limited = await client.post("/search/publications", json={"query": "Example"})
    assert limited.status_code == 429
    assert int(limited.headers["Retry-After"]) > 0
    assert (await client.get(path)).status_code == 200
    # Removing the limiter does not remove private-content authorization.
    other = User(display_name="Other listener")
    session.add(other)
    await session.commit()
    async with make_client(other) as outsider:
        assert (await outsider.get(path)).status_code == 404


async def test_feed_text_downloads_do_not_use_publication_budget(client, respx_mock, article_xml, monkeypatch):
    monkeypatch.setattr(articles, "FULL_TEXT_THRESHOLD", 10)
    feed_id = (await subscribe(client, respx_mock, article_xml)).json()["id"]
    episode = (await client.get(f"/feeds/{feed_id}/episodes")).json()[0]
    monkeypatch.setattr(feeds, "_feed_operation_limit", SlidingWindow(limit=1, window_seconds=60))
    for _ in range(25):
        assert (await client.get(f"/episodes/{episode['id']}/text")).status_code == 200


@pytest.mark.parametrize("cached", [False, True])
async def test_long_feed_preview_retries_until_complete(session, respx_mock, cached):
    opening = "The survey recorded changes in the river over thirty years. " * 18
    preview = f'<p>{opening}</p><p><a href="https://example.com/water">Continue reading →</a></p>'
    episode = Episode(
        guid="water",
        title="Water",
        link="https://example.com/water",
        content_html=preview,
        article_text=articles.article_text(preview) if cached else None,
        article_html=articles.sanitised(preview) if cached else None,
    )
    session.add(Feed(url=FEED_URL, title="Essays", episodes=[episode]))
    await session.commit()
    assert articles.known_word_count(episode) is None
    page = respx_mock.get(episode.link).respond(
        text=f"<article><p>{opening}</p><p>More survey data.</p><p>Subscribe to continue reading.</p></article>"
    )
    teaser, _ = await articles.content_for(session, episode)
    assert "Continue reading" in teaser
    assert articles.known_word_count(episode) is None
    assert episode.article_extraction_version is None

    page.respond(
        text=f"""<article><p>{opening}</p><p hidden>Hidden draft.</p>
        <p>The researchers published their final conclusions in June.</p></article>"""
    )
    full, html = await articles.content_for(session, episode)
    assert html and "final conclusions" in full and "final conclusions" in html
    assert "Hidden draft" not in full and "Continue reading" not in full
    assert articles.known_word_count(episode) == len(full.split())
    assert await articles.content_for(session, episode) == (full, html)
    assert page.call_count == 2


async def test_long_complete_feed_with_subscription_discussion_needs_no_fetch(session, respx_mock):
    body = "<p>Subscribe to continue reading.</p><p>" + "The news industry has changed. " * 30 + "</p>"
    episode = Episode(guid="news", title="News", link="https://example.com/news", content_html=body)
    session.add(Feed(url=FEED_URL, title="Essays", episodes=[episode]))
    await session.commit()
    assert articles.known_word_count(episode)
    assert (await articles.content_for(session, episode))[0] == articles.article_text(body)
    assert not respx_mock.calls
