"""Exercise the current cross-platform API contract and export live exchanges.

Unlike `test_released_client_contract.py` (which guards the frozen v1.4.1
baseline), this test tracks today's additive endpoints shared by the current
Swift and Android clients: guarded podcast progress, guarded article bookmarks,
library actions, streaming voice commands, newsletters, and saved articles.
"""

from __future__ import annotations

import asyncio
import json
import os
from datetime import UTC, datetime
from pathlib import Path

from httpx import ASGITransport, AsyncClient

from audioreader.auth.dependencies import get_current_user
from audioreader.config import settings
from audioreader.db import get_session
from audioreader.llm.openai_responses import ResponseCompleted
from audioreader.llm.provider import get_conversation_llm_client
from audioreader.main import create_app
from audioreader.models import Episode, Feed, Subscription


async def test_current_client_exchanges(client, session, user, monkeypatch):
    monkeypatch.setattr(settings, "command_rate_limit_per_minute", 0)
    monkeypatch.setattr(settings, "library_action_rate_limit_per_minute", 0)
    monkeypatch.setattr(settings, "inbound_email_domain", "inbox.example.com")
    monkeypatch.setattr(settings, "inbound_email_secret", "test-only")

    feed = Feed(id=101, url="https://example.com/feed.xml", title="Contract library")
    podcast = Episode(
        id=201,
        feed=feed,
        guid="contract-podcast",
        title="The Congress of Vienna",
        audio_url="https://cdn.example.com/201.mp3",
        duration_seconds=2700,
        published_at=datetime(2026, 9, 1, 12, 0, 0, 123456, tzinfo=UTC),
    )
    article = Episode(
        id=202,
        feed=feed,
        guid="contract-article",
        title="A written article",
        description="An article available offline.",
        article_text="An article available offline. Second sentence for bookmarking.",
        published_at=datetime(2026, 9, 2, 12, 0, 0, tzinfo=UTC),
    )
    session.add_all([feed, podcast, article, Subscription(user_id=user.id, feed=feed)])
    await session.commit()

    exchanges: list[dict[str, object]] = []

    async def exchange(name: str, method: str, path: str, body: dict[str, object] | None = None, status: int = 200):
        response = await client.request(method, path, **({"json": body} if body is not None else {}))
        assert response.status_code == status, (name, response.status_code, response.text)
        exchanges.append(
            {
                "name": name,
                "method": method,
                "path": path,
                "request": body,
                "status": status,
                "response": response.text,
            }
        )
        return response.json() if response.content else None

    me = await exchange("me", "GET", "/me")
    assert me["id"]

    feeds = await exchange("feeds", "GET", "/feeds")
    assert feeds[0]["id"] == 101

    episodes = await exchange("episodes", "GET", "/feeds/101/episodes")
    assert len(episodes) == 2

    episodes_query = await exchange("episodesQuery", "GET", "/feeds/101/episodes?limit=50&q=")
    assert len(episodes_query) == 2

    recent = await exchange("recent", "GET", "/episodes?limit=30")
    assert len(recent) == 2

    saved = await exchange("saved", "GET", "/saved")
    assert isinstance(saved, list)

    episode = await exchange("episode", "GET", "/episodes/201")
    progress_revision = episode["progress_revision"]
    assert isinstance(progress_revision, str) and len(progress_revision) == 64

    podcast_progress = await exchange(
        "podcastProgress",
        "PUT",
        "/episodes/201/progress",
        {
            "request_id": "contract-podcast-progress-1",
            "expected_revision": progress_revision,
            "position_seconds": 45.5,
            "completed": False,
        },
    )
    assert podcast_progress["episode"]["position_seconds"] == 45.5
    assert podcast_progress["accepted_revision"] == podcast_progress["episode"]["progress_revision"]

    text_payload = await exchange("text", "GET", "/episodes/202/text")
    article_progress = text_payload["article_progress"]
    assert article_progress is not None
    assert len(article_progress["revision"]) == 64
    assert len(article_progress["text_version"]) == 64

    playback = await exchange("articlePlayback", "GET", "/episodes/202/article-progress")
    assert playback["episode"]["id"] == 202
    assert playback["progress"]["revision"] == article_progress["revision"]

    bookmark_receipt = await exchange(
        "articleProgress",
        "PUT",
        "/episodes/202/article-progress",
        {
            "request_id": "contract-article-progress-1",
            "expected_revision": article_progress["revision"],
            "text_version": article_progress["text_version"],
            "content_id": article_progress["content_id"],
            "offset_utf16": 30,
            "completed": False,
        },
    )
    assert bookmark_receipt["progress"]["bookmark"]["offset_utf16"] == 30
    assert bookmark_receipt["accepted_revision"] == bookmark_receipt["progress"]["revision"]

    search = await exchange("search", "GET", "/search/episodes?q=Vienna")
    assert search[0]["id"] == 201

    dismiss_action = await exchange(
        "libraryActionDismiss",
        "POST",
        "/actions",
        {"action": "dismiss", "episode_id": 201, "request_id": "contract-dismiss-1"},
    )
    assert dismiss_action["action"] == "dismiss"

    restore_action = await exchange(
        "libraryActionRestore",
        "POST",
        "/actions",
        {"action": "restore", "episode_id": 201, "request_id": "contract-restore-1"},
    )
    assert restore_action["action"] == "restore"

    await exchange("playedState", "PUT", "/episodes/201/state", {"played": True}, status=204)
    await exchange("restoreState", "PUT", "/episodes/201/state", {"played": False, "dismissed": False}, status=204)

    newsletter_address = await exchange("newsletterAddress", "GET", "/newsletters/address")
    assert newsletter_address["address"].endswith("@inbox.example.com")

    await exchange("pendingNewsletters", "GET", "/newsletters/pending")

    consent = await exchange("consent", "PUT", "/me/ai-data-sharing", {"granted": True})
    assert consent["ai_data_sharing_consented"] is True

    await exchange("clearLatest", "DELETE", "/episodes", status=204)
    await exchange("unsubscribe", "DELETE", "/feeds/101", status=204)

    class StreamedQuestion:
        async def stream(self, **kwargs):
            yield ResponseCompleted(
                {
                    "output": [
                        {
                            "type": "function_call",
                            "name": "ask_clarification",
                            "call_id": "question",
                            "arguments": json.dumps(
                                {
                                    "action": "other",
                                    "target_ids": [],
                                    "question": "Which show would you like?",
                                    "remaining_request": "Choose a show",
                                }
                            ),
                        }
                    ]
                }
            )

    app = create_app()
    app.dependency_overrides[get_session] = lambda: session
    app.dependency_overrides[get_current_user] = lambda: user
    app.dependency_overrides[get_conversation_llm_client] = StreamedQuestion
    stream_body = {
        "supports_compound_actions": True,
        "transcript": "which show",
        "turns": [],
        "request_id": "contract-stream-1",
        "recent_actions": [],
    }
    async with AsyncClient(transport=ASGITransport(app=app), base_url="http://test") as streaming:
        response = await streaming.post("/command/stream", json=stream_body)
    assert response.status_code == 200, response.text
    envelopes = [json.loads(line) for line in response.text.splitlines() if line]
    results = [item["response"] for item in envelopes if item["type"] == "result"]
    assert len(results) == 1 and results[0]["expects_reply"] is True
    exchanges.append(
        {
            "name": "stream",
            "method": "POST",
            "path": "/command/stream",
            "request": stream_body,
            "status": 200,
            "response": response.text,
        }
    )

    if output := os.environ.get("MAGPIE_CURRENT_CONTRACT_OUTPUT"):
        await asyncio.to_thread(Path(output).write_text, json.dumps(exchanges, indent=2) + "\n")
