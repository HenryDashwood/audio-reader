from datetime import timedelta

import pytest
from sqlalchemy import func, select

from audioreader import saved
from audioreader.auth.service import delete_user
from audioreader.feeds import service
from audioreader.feeds.poller import prune_orphaned_feeds
from audioreader.models import (
    ArticleContent,
    Episode,
    Feed,
    PlaybackPosition,
    SavedArticle,
    Subscription,
    User,
    utcnow,
)

URL = "https://example.com/essay"


def page(title="Private essay", text="The original private words"):
    paragraphs = "".join(
        f"<p>{text}. This paragraph explains the subject in enough detail to be a useful article, "
        "with evidence and examples for the reader.</p>"
        for _ in range(8)
    )
    return (
        f"<html><head><title>{title}</title></head><body><article><h1>{title}</h1>{paragraphs}</article></body></html>"
    )


async def capture(client, **fields):
    response = await client.post("/saved", json={"url": URL, "html": page(), **fields})
    assert response.status_code == 200, response.text
    return response.json()


async def test_capture_artwork_stays_private_and_follows_selected_snapshot(client, session, make_client):
    def illustrated(image):
        return page().replace("</head>", f'<meta property="og:image" content="{image}"></head>')

    first = await capture(client, html=illustrated("/private-first.jpg"))
    assert first["image_url"] == "https://example.com/private-first.jpg"
    assert (await session.get(Episode, first["id"])).image_url is None
    await client.put(
        f"/episodes/{first['id']}/position", json={"position_seconds": 42, "content_id": first["content_id"]}
    )
    second = await capture(client, html=illustrated("/private-second.jpg"))
    assert second["image_url"] == first["image_url"]
    assert second["content_id"] == first["content_id"]
    updated = (
        await client.post("/saved/replace", json={"url": URL, "html": illustrated("/private-second.jpg")})
    ).json()
    assert updated["image_url"] == "https://example.com/private-second.jpg"
    assert updated["content_id"] != first["content_id"]
    assert updated["position_seconds"] == 42  # Artwork changes do not restart speech.
    assert (await session.get(ArticleContent, first["content_id"])).image_url == first["image_url"]
    assert (await client.get("/saved")).json()[0]["image_url"] == updated["image_url"]
    assert (await client.get(f"/episodes/{first['id']}")).json()["image_url"] == updated["image_url"]
    other = User(display_name="Other")
    session.add(other)
    await session.commit()
    async with make_client(other) as outsider:
        other_copy = await capture(outsider, html=illustrated("/other.jpg"))
        assert other_copy["id"] == first["id"]
        assert other_copy["image_url"] == "https://example.com/other.jpg"
    assert (await client.get("/saved")).json()[0]["image_url"] == updated["image_url"]


async def test_url_capture_uses_redirected_page_for_artwork_without_extra_fetch(client, monkeypatch):
    calls = []

    async def fetch(url, **kwargs):
        calls.append(url)
        html = page().replace("</head>", '<meta property="og:image" content="images/share.jpg"></head>')
        return html.encode(), "https://publisher.example/news/story"

    monkeypatch.setattr(saved, "fetch_public_bytes", fetch)
    item = (await client.post("/saved", json={"url": URL})).json()
    assert item["image_url"] == "https://publisher.example/news/images/share.jpg"
    assert item["has_text"]
    assert calls == [URL]


async def test_old_saved_copy_uses_standard_favicon_without_changing_content(client, session):
    first = await capture(client)
    content = await session.get(ArticleContent, first["content_id"])
    assert content.image_url is None
    item = (await client.get("/saved")).json()[0]
    assert item["image_url"] == "https://example.com/favicon.ico"
    assert item["content_id"] == first["content_id"]
    assert item["saved_at"] == first["saved_at"]


async def test_article_envelope_keeps_artwork_out_of_spoken_and_reader_text(client):
    html = page().replace(
        "</head>",
        f'<link rel="canonical" href="{URL}"><meta property="og:image" content="http://example.com/share.jpg"></head>',
    )
    item = await capture(client, html=html, content_format="article")
    assert item["image_url"] == "https://example.com/share.jpg"
    text = (await client.get(f"/episodes/{item['id']}/text")).json()
    assert "share.jpg" not in text["text"]
    assert "share.jpg" not in text["html"]


async def test_invalid_article_envelope_cannot_supply_artwork(client):
    html = page().replace(
        "</head>",
        '<link rel="canonical" href="https://example.com/another">'
        '<meta property="og:image" content="https://example.com/wrong.jpg"></head>',
    )
    item = await capture(client, html=html, content_format="article")
    assert item["content_id"] is None
    assert item["capture_error"]
    assert item["image_url"] == "https://example.com/favicon.ico"


def test_artwork_migration_preserves_historical_snapshots():
    import importlib.util
    from pathlib import Path

    import sqlalchemy as sa
    from alembic.migration import MigrationContext
    from alembic.operations import Operations

    path = Path(__file__).parents[1] / "alembic/versions/a19d6e7f2c84_saved_article_artwork.py"
    spec = importlib.util.spec_from_file_location("artwork_migration", path)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    with sa.create_engine("sqlite://").begin() as connection:
        connection.exec_driver_sql("CREATE TABLE article_contents (id INTEGER PRIMARY KEY, text TEXT, digest TEXT)")
        connection.exec_driver_sql("INSERT INTO article_contents VALUES (12, 'Original speech', 'original-digest')")
        with Operations.context(MigrationContext.configure(connection)):
            module.upgrade()
        assert connection.exec_driver_sql("SELECT * FROM article_contents").one() == (
            12,
            "Original speech",
            "original-digest",
            None,
        )
        with Operations.context(MigrationContext.configure(connection)):
            module.downgrade()
        assert connection.exec_driver_sql("SELECT * FROM article_contents").one() == (
            12,
            "Original speech",
            "original-digest",
        )


async def test_standalone_capture_is_private_and_does_not_subscribe(client, session, make_client):
    item = await capture(client)
    assert item["content_id"] and item["saved_at"] and item["has_text"]
    assert (await session.get(Episode, item["id"])).feed_id is None
    assert await session.scalar(select(func.count()).select_from(Subscription)) == 0
    other = User(display_name="Other")
    session.add(other)
    await session.commit()
    async with make_client(other) as outsider:
        assert (await outsider.get("/saved")).json() == []
        for suffix in ("", "/text", f"/text?content_id={item['content_id']}"):
            assert (await outsider.get(f"/episodes/{item['id']}{suffix}")).status_code == 404
        assert (
            await outsider.put(f"/episodes/{item['id']}/position", json={"position_seconds": 10})
        ).status_code == 404
        assert (await outsider.put(f"/episodes/{item['id']}/state", json={"played": True})).status_code == 404
        assert (await outsider.get("/search/episodes", params={"q": "Private"})).json() == []


async def test_multiple_private_captures_keep_selection_and_progress(client, session):
    first = await capture(client)
    response = await client.put(
        f"/episodes/{first['id']}/position", json={"position_seconds": 42, "content_id": first["content_id"]}
    )
    assert response.status_code == 204
    second = await capture(client, html=page(text="Completely changed words"))
    assert second["id"] == first["id"]
    assert second["content_id"] == first["content_id"]
    assert second["position_seconds"] == 42
    assert await session.scalar(select(func.count()).select_from(ArticleContent)) == 2
    third = await capture(client, html=page(text="Completely changed words"))
    assert third["content_id"] == first["content_id"]
    assert await session.scalar(select(func.count()).select_from(ArticleContent)) == 2
    body = (await client.get(f"/episodes/{first['id']}/text")).json()
    assert "original private words" in body["text"]
    other_id = await session.scalar(select(ArticleContent.id).where(ArticleContent.id != first["content_id"]))
    assert (
        await client.put(f"/episodes/{first['id']}/position", json={"position_seconds": 99, "content_id": other_id})
    ).status_code == 409
    # An old client's unversioned tick cannot overwrite the selected copy.
    await client.put(f"/episodes/{first['id']}/position", json={"position_seconds": 100})
    assert (await client.get(f"/episodes/{first['id']}")).json()["position_seconds"] == 42


@pytest.mark.parametrize("route", ["/saved", "/saved/replace"])
@pytest.mark.parametrize("with_html", [False, True])
async def test_browser_resave_reopens_finished_article_and_rejects_stale_progress(
    client, route, with_html, respx_mock
):
    first = await capture(client)
    episode_id = first["id"]
    text_url = f"/episodes/{episode_id}/text"
    initial = (await client.get(text_url)).json()["article_progress"]
    completion = {
        "request_id": "finish-before-resave",
        "expected_revision": initial["revision"],
        "text_version": initial["text_version"],
        "content_id": first["content_id"],
        "offset_utf16": 20,
        "completed": True,
    }
    progress_url = f"/episodes/{episode_id}/article-progress"
    completed = await client.put(progress_url, json=completion)
    assert completed.status_code == 200
    finished = completed.json()["progress"]
    respx_mock.get(URL).respond(200, text=page())
    response = await client.post(route, json={"url": URL, **({"html": page()} if with_html else {})})
    assert response.status_code == 200, response.text
    reopened = response.json()
    assert reopened["id"] == episode_id
    assert reopened["content_id"] == first["content_id"]
    assert reopened["saved_at"] == first["saved_at"]
    assert not reopened["completed"]
    assert reopened["position_seconds"] == 0
    assert reopened["article_bookmark"] is None
    assert (await client.get("/saved")).json() == [reopened]
    progress = (await client.get(text_url)).json()["article_progress"]
    assert progress["revision"] != finished["revision"]
    assert progress["bookmark"] is None
    # Neither a queued old completion nor a replayed receipt can finish it again.
    stale = completion | {"request_id": "late-finish", "expected_revision": finished["revision"]}
    assert (await client.put(progress_url, json=stale)).status_code == 409
    replay = (await client.put(progress_url, json=completion)).json()
    assert not replay["episode"]["completed"]
    assert replay["progress"] == progress


async def test_retrying_preparation_does_not_reopen_finished_article(client):
    first = await capture(client)
    state = await client.put(f"/episodes/{first['id']}/state", json={"played": True})
    assert state.status_code == 204
    response = await client.post(f"/saved/{first['id']}/retry")
    assert response.status_code == 200
    assert response.json()["completed"]


async def test_failed_browser_replacement_does_not_reopen_finished_article(client):
    first = await capture(client)
    await client.put(f"/episodes/{first['id']}/state", json={"played": True})
    response = await client.post("/saved/replace", json={"url": URL, "html": "<p>Sign in to read</p>"})
    assert response.status_code == 422
    assert (await client.get(f"/episodes/{first['id']}")).json()["completed"]


async def test_explicit_replacement_preserves_identity_date_and_old_version(client, session):
    first = await capture(client)
    await client.put(
        f"/episodes/{first['id']}/position",
        json={"position_seconds": 42, "completed": True, "content_id": first["content_id"]},
    )
    response = await client.post("/saved/replace", json={"url": URL, "html": page(text="Corrected article words")})
    assert response.status_code == 200, response.text
    updated = response.json()
    assert updated["id"] == first["id"]
    assert updated["saved_at"] == first["saved_at"]
    assert updated["content_id"] != first["content_id"]
    assert updated["position_seconds"] == 0
    assert not updated["completed"]
    old = (await client.get(f"/episodes/{first['id']}/text?content_id={first['content_id']}")).json()
    assert "original private words" in old["text"]
    assert "Corrected article words" in (await client.get(f"/episodes/{first['id']}/text")).json()["text"]
    assert (
        await client.put(
            f"/episodes/{first['id']}/position",
            json={"position_seconds": 99, "content_id": first["content_id"]},
        )
    ).status_code == 409
    await client.put(
        f"/episodes/{first['id']}/position", json={"position_seconds": 12, "content_id": updated["content_id"]}
    )
    # Retrying an acknowledged offline replacement cannot reset newly made progress.
    again = await client.post("/saved/replace", json={"url": URL, "html": page(text="Corrected article words")})
    assert again.json()["content_id"] == updated["content_id"]
    assert again.json()["position_seconds"] == 12


async def test_replacement_with_same_speech_keeps_progress(client):
    first = await capture(client)
    await client.put(
        f"/episodes/{first['id']}/position", json={"position_seconds": 42, "content_id": first["content_id"]}
    )
    response = await client.post("/saved/replace", json={"url": URL, "title": "Revised title", "html": page()})
    assert response.status_code == 200
    assert response.json()["title"] == "Revised title"
    assert response.json()["position_seconds"] == 42


async def test_failed_replacement_keeps_current_copy_and_progress(client, respx_mock):
    first = await capture(client)
    await client.put(
        f"/episodes/{first['id']}/position", json={"position_seconds": 42, "content_id": first["content_id"]}
    )
    respx_mock.get(URL).respond(403)
    response = await client.post("/saved/replace", json={"episode_id": first["id"]})
    assert response.status_code == 422
    assert "unchanged" in response.json()["detail"]
    current = (await client.get(f"/episodes/{first['id']}")).json()
    assert current["content_id"] == first["content_id"]
    assert current["position_seconds"] == 42
    assert current["capture_error"] is None


async def test_replace_fetches_again_and_does_not_use_selected_copy(client, respx_mock):
    first = await capture(client)
    route = respx_mock.get(URL).respond(200, text=page(text="Freshly fetched body"))
    response = await client.post("/saved/replace", json={"episode_id": first["id"]})
    assert response.status_code == 200
    assert route.call_count == 1
    assert response.json()["content_id"] != first["content_id"]
    assert response.json()["saved_at"] == first["saved_at"]


async def test_replacement_requires_an_existing_owned_save(client, session, make_client):
    assert (await client.post("/saved/replace", json={"url": URL, "html": page()})).status_code == 404
    first = await capture(client)
    other = User(display_name="Other")
    session.add(other)
    await session.commit()
    async with make_client(other) as outsider:
        assert (
            await outsider.post("/saved/replace", json={"episode_id": first["id"], "html": page()})
        ).status_code == 404
        assert (await outsider.post("/saved/replace", json={"url": URL, "html": page()})).status_code == 404


@pytest.mark.parametrize(
    "hidden", ['style="display:none"', 'style="visibility: hidden !important"', 'aria-hidden="true"', "hidden"]
)
def test_hidden_article_cannot_displace_main_body(hidden):
    main = page(title="City gardens provide shade", text="Visible garden story")
    other = page(title="Satellite technology", text="Unrelated satellite story")
    raw = main.replace("</body>", f"<div {hidden}>{other}</div></body>")
    html, _ = saved.extract(raw, browser=True)
    assert "Visible garden story" in html
    assert "Unrelated satellite story" not in html


def test_multiple_articles_require_a_matching_headline():
    first = page(title="City gardens provide shade", text="Visible garden story")
    other = (
        "<article><h1>Satellite technology is changing</h1>" + "<p>Unrelated satellite story. " * 40 + "</p></article>"
    )
    raw = first.replace("</body>", other + "</body>")
    html, _ = saved.extract(raw, browser=True)
    assert "Visible garden story" in html
    assert "Unrelated satellite story" not in html
    raw = raw.replace("<title>City gardens provide shade</title>", "<title>News page</title>")
    assert saved.extract(raw, browser=True)[0] == ""


def test_publisher_comments_and_processing_instructions_do_not_break_extraction():
    raw = page().replace("<body>", "<body><!-- publisher widget --><?publisher metadata?>")
    html, _ = saved.extract(raw)
    assert "original private words" in html


async def test_reader_capture_preserves_body_and_checks_identity(client):
    raw = (
        f'<html><head><title>Reader headline</title><link rel="canonical" href="{URL}"></head>'
        "<body><article><h2>Opening section</h2><p>A short opening that must not be re-extracted away.</p>"
        "<p>Second paragraph with <em>emphasis</em>.</p><script>alert(1)</script></article></body></html>"
    )
    response = await client.post(
        "/saved",
        json={
            "url": URL,
            "title": "Unrelated transport title",
            "html": raw,
            "content_format": "article",
        },
    )
    assert response.status_code == 200
    first = response.json()
    assert first["title"] == "Reader headline"
    text = (await client.get(f"/episodes/{first['id']}/text")).json()
    assert "short opening" in text["text"] and "Second paragraph" in text["text"]
    assert "<em>emphasis</em>" in text["html"] and "<script" not in text["html"]
    response = await client.post(
        "/saved/replace",
        json={
            "url": URL,
            "html": raw.replace(URL, "https://example.com/other"),
            "content_format": "article",
        },
    )
    assert response.status_code == 422
    assert (await client.get(f"/episodes/{first['id']}")).json()["content_id"] == first["content_id"]


async def test_same_url_different_users_never_share_private_text(client, session, make_client):
    first = await capture(client)
    other = User(display_name="Other")
    session.add(other)
    await session.commit()
    async with make_client(other) as outsider:
        second = await capture(outsider, html=page(text="The other account words"))
        assert second["id"] == first["id"]
        assert second["content_id"] != first["content_id"]
        response = await outsider.get(f"/episodes/{first['id']}/text?content_id={first['content_id']}")
        assert response.status_code == 404
        assert "other account words" in (await outsider.get(f"/episodes/{first['id']}/text")).json()["text"]


async def test_failed_extraction_keeps_link_then_retry_can_prepare_it(client, respx_mock):
    route = respx_mock.get(URL).respond(503)
    response = await client.post("/saved", json={"url": URL})
    assert response.status_code == 200
    item = response.json()
    assert item["capture_error"] and not item["has_text"]
    assert (await client.get(f"/episodes/{item['id']}/text")).status_code == 422
    route.respond(200, text=page(), content_type="text/html")
    response = await client.post(f"/saved/{item['id']}/retry")
    assert response.status_code == 200
    assert response.json()["content_id"] and response.json()["capture_error"] is None


@pytest.mark.parametrize("status", [401, 403, 429])
async def test_refused_web_fetch_recovers_by_sharing_browser_content(client, respx_mock, status):
    route = respx_mock.get(URL).respond(status)
    response = await client.post("/saved", json={"url": URL})
    assert response.status_code == 200
    item = response.json()
    if status == 429:
        assert "limited Magpie's requests" in item["capture_error"]
        assert "security check" in item["capture_error"]
        assert "full article is visible" in item["capture_error"]
    else:
        assert "refused Magpie's request" in item["capture_error"]
    assert "Safari" in item["capture_error"]
    assert not item["has_text"] and item["content_id"] is None

    # Safari shares its loaded page; this must repair the existing link without
    # another server fetch, a duplicate Saved item, or a changed save date.
    fetch_count = route.call_count
    repaired = await capture(client)
    assert route.call_count == fetch_count
    assert repaired["id"] == item["id"]
    assert repaired["saved_at"] == item["saved_at"]
    assert repaired["has_text"] and repaired["content_id"]
    assert repaired["capture_error"] is None
    assert len((await client.get("/saved")).json()) == 1
    text = (await client.get(f"/episodes/{item['id']}/text")).json()["text"]
    assert "original private words" in text


async def test_reconcile_preserves_identity_private_copy_and_position(client, session, user, respx_mock, make_client):
    first = await capture(client)
    await client.put(
        f"/episodes/{first['id']}/position", json={"position_seconds": 42, "content_id": first["content_id"]}
    )
    rss = (
        '<rss version="2.0"><channel><title>Publication</title><link>https://example.com</link>'
        "<description>Essays</description><item><guid>published-1</guid><title>Public title</title>"
        f"<link>{URL}</link><description>A public summary</description></item></channel></rss>"
    )
    respx_mock.get("https://example.com/feed").respond(200, text=rss)
    respx_mock.get("https://example.com/").respond(200, text="<html></html>")
    feed = await service.subscribe(session, "https://example.com/feed", user)
    article = await session.get(Episode, first["id"])
    assert article.feed_id == feed.id
    assert article.title == "Public title"
    assert article.article_text is None
    assert (await client.get(f"/episodes/{first['id']}")).json()["position_seconds"] == 42
    assert "original private words" in (await client.get(f"/episodes/{first['id']}/text")).json()["text"]
    other = User(display_name="Other")
    session.add(other)
    await session.commit()
    async with make_client(other) as outsider:
        assert (await outsider.get(f"/episodes/{first['id']}")).json()["title"] == "Public title"
        assert (
            await outsider.get(f"/episodes/{first['id']}/text?content_id={first['content_id']}")
        ).status_code == 404
    await service.unsubscribe(session, feed.id, user)
    feed.created_at = utcnow() - timedelta(days=365)
    await session.commit()
    assert await prune_orphaned_feeds(session) == 0
    assert len((await client.get("/saved")).json()) == 1


async def test_save_existing_preserves_historical_speech_and_progress(client, session, user):
    feed = Feed(url="https://example.com/feed", title="Publication")
    episode = Episode(
        feed=feed, guid="1", title="Essay", article_text="Historical speech", article_html="<p>Historical speech</p>"
    )
    session.add(episode)
    await session.flush()
    session.add(PlaybackPosition(user_id=user.id, episode_id=episode.id, position_seconds=12))
    await session.commit()
    item = (await client.post("/saved", json={"episode_id": episode.id})).json()
    assert item["position_seconds"] == 12
    assert (await client.get(f"/episodes/{episode.id}/text")).json()["text"] == "Historical speech"
    await client.delete(f"/saved/{episode.id}")
    assert (await client.get("/saved")).json() == []
    assert (await client.get(f"/episodes/{episode.id}")).json()["position_seconds"] == 12


async def test_account_deletion_erases_private_snapshots(client, session, user):
    await capture(client)
    await delete_user(session, user)
    assert await session.scalar(select(func.count()).select_from(ArticleContent)) == 0
    assert await session.scalar(select(func.count()).select_from(SavedArticle)) == 0


@pytest.mark.parametrize(
    "url", ["file:///etc/passwd", "https://user:password@example.com/a", "https://example.com:8000/a"]
)
async def test_reject_non_web_or_credential_urls(client, url):
    assert (await client.post("/saved", json={"url": url})).status_code == 422


async def test_content_is_sanitized(client):
    item = await capture(
        client,
        html=page().replace("</article>", '<script>alert(1)</script><a href="javascript:alert(1)">bad</a></article>'),
    )
    html = (await client.get(f"/episodes/{item['id']}/text")).json()["html"]
    assert "<script" not in html and "javascript:" not in html


def test_url_identity_preserves_meaningful_queries():
    assert saved.normalize_url("https://EXAMPLE.com:443/a?token=one#section") == "https://example.com/a?token=one"
    assert saved.normalize_url("https://example.com/a?token=one") != saved.normalize_url(
        "https://example.com/a?token=two"
    )


async def test_saved_titles_are_searchable_by_voice_and_in_app(client, session, user):
    from audioreader.commands import library
    from audioreader.commands import service as commands

    item = await capture(client, title="An unexpected otter")
    results = (await client.get("/search/episodes", params={"q": "otter"})).json()
    assert [row["id"] for row in results] == [item["id"]]
    candidates = await commands.build_candidates(session, user, "read the otter article I saved")
    assert any(c.id == item["id"] and c.title == "An unexpected otter" for c in candidates)
    matches = await library.search(
        session, user, query="otter", unheard=True, kind="article", max_seconds=None, saved_only=True
    )
    assert [c.id for c in matches] == [item["id"]]


async def test_private_episode_cannot_be_injected_into_voice_context(client, session, make_client):
    from audioreader.commands.service import _now_playing

    item = await capture(client)
    other = User(display_name="Other")
    session.add(other)
    await session.commit()
    assert await _now_playing(session, item["id"], other) is None


async def test_pruning_a_newsletter_retains_saved_issue(client, session, user):
    from audioreader.newsletters.service import _delete_contents

    feed = Feed(url="email://private", title="Private newsletter", source="email", owner_user_id=user.id)
    episode = Episode(
        feed=feed, guid="1", title="Issue", article_text="Saved issue", article_html="<p>Saved issue</p>"
    )
    session.add(episode)
    await session.commit()
    await client.post("/saved", json={"episode_id": episode.id})
    await _delete_contents(session, feed)
    await session.commit()
    assert (await client.get(f"/episodes/{episode.id}/text")).json()["text"] == "Saved issue"


def test_migration_preserves_existing_article_and_progress():
    import importlib.util
    from pathlib import Path

    import sqlalchemy as sa
    from alembic.migration import MigrationContext
    from alembic.operations import Operations

    migration = Path(__file__).parents[1] / "alembic/versions/c726d310e953_saved_articles.py"
    spec = importlib.util.spec_from_file_location("saved_migration", migration)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    engine = sa.create_engine("sqlite://")
    with engine.begin() as connection:
        connection.exec_driver_sql("CREATE TABLE users (id CHAR(32) PRIMARY KEY)")
        connection.exec_driver_sql("CREATE TABLE feeds (id INTEGER PRIMARY KEY)")
        connection.exec_driver_sql(
            "CREATE TABLE episodes (id INTEGER PRIMARY KEY, feed_id INTEGER NOT NULL, "
            "title TEXT, CONSTRAINT fk_episodes_feed_id_feeds FOREIGN KEY (feed_id) "
            "REFERENCES feeds(id) ON DELETE CASCADE)"
        )
        connection.exec_driver_sql(
            "CREATE TABLE playback_positions (user_id CHAR(32), episode_id INTEGER, position_seconds FLOAT, "
            "PRIMARY KEY (user_id, episode_id))"
        )
        connection.exec_driver_sql("INSERT INTO feeds VALUES (1)")
        connection.exec_driver_sql("INSERT INTO episodes VALUES (10, 1, 'Historical article')")
        connection.exec_driver_sql("INSERT INTO playback_positions VALUES ('user', 10, 42)")
        with Operations.context(MigrationContext.configure(connection)):
            module.upgrade()
        assert connection.scalar(sa.text("SELECT title FROM episodes WHERE id=10")) == "Historical article"
        assert connection.scalar(sa.text("SELECT position_seconds FROM playback_positions WHERE episode_id=10")) == 42
        columns = {c["name"]: c for c in sa.inspect(connection).get_columns("episodes")}
        assert columns["feed_id"]["nullable"]
        assert "article_contents" in sa.inspect(connection).get_table_names()
        with Operations.context(MigrationContext.configure(connection)):
            module.downgrade()
        assert not {c["name"]: c for c in sa.inspect(connection).get_columns("episodes")}["feed_id"]["nullable"]


async def test_offline_capture_keeps_original_save_date(client):
    original = (utcnow() - timedelta(days=2)).isoformat()
    item = await capture(client, saved_at=original)
    from datetime import datetime

    assert datetime.fromisoformat(item["saved_at"]) == datetime.fromisoformat(original)


def test_private_capture_validation_does_not_enter_telemetry():
    from types import SimpleNamespace

    from audioreader.telemetry import _request_attributes

    attributes = _request_attributes(
        SimpleNamespace(url=SimpleNamespace(path="/saved")),
        {
            "errors": [
                {
                    "type": "string_too_long",
                    "loc": ["body", "html"],
                    "input": "private words",
                    "ctx": {"value": "private"},
                }
            ]
        },
    )
    assert attributes == {"errors": [{"type": "string_too_long", "loc": ["body", "html"]}]}


def test_short_paywall_interstitial_is_not_a_readable_article():
    html, _ = saved.extract(
        "<html><body><article><h1>The essay</h1><p>Subscribe to continue reading. "
        "Already a subscriber? Sign in to read the full article.</p></article></body></html>",
        browser=True,
    )
    assert html == ""


async def test_saved_metadata_queries_are_constant(session, user, client):
    from sqlalchemy import event

    statements = []

    def count(_conn, _cursor, statement, *_args):
        if statement.startswith("SELECT"):
            statements.append(statement)

    event.listen(session.get_bind(), "before_cursor_execute", count)
    counts = []
    for size in (1, 149):
        for i in range(size):
            episode = Episode(title=f"Item {size}-{i}", guid=f"{size}-{i}", link=f"https://example.test/{size}/{i}")
            session.add(episode)
            await session.flush()
            session.add(SavedArticle(user_id=user.id, episode_id=episode.id, saved_at=utcnow()))
        await session.commit()
        statements.clear()
        result = await client.get("/saved")
        assert len(result.json()) == (1 if size == 1 else 150)
        counts.append(len(statements))
    assert counts[1] <= counts[0] + 1
    assert counts[1] <= 11
