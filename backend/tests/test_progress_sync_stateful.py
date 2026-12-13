"""Stateful property-based tests for Guarded Progress Sync (docs/progress-sync.md).

Exercises randomized interleaved sequences of guarded writes, exact retries,
mutated request-ID reuse, stale offline tokens, legacy seconds writes, filing,
grouped sibling copies, receipt expiry, invalid UTF-16 offsets, and saved text
replacement against the real FastAPI app and SQLAlchemy models.
"""

from __future__ import annotations

import asyncio
from datetime import timedelta
from typing import Any

from httpx import ASGITransport, AsyncClient
from hypothesis import settings as hypothesis_settings
from hypothesis import strategies as st
from hypothesis.stateful import RuleBasedStateMachine, invariant, precondition, rule
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession, async_sessionmaker, create_async_engine

from audioreader.auth.dependencies import get_current_user
from audioreader.db import get_session
from audioreader.main import create_app
from audioreader.models import (
    ArticleContent,
    ArticleProgressReceipt,
    Base,
    Episode,
    Feed,
    PodcastProgressReceipt,
    SavedArticle,
    Subscription,
    User,
    utcnow,
)
from audioreader.routers.auth import AI_DATA_SHARING_CONSENT_VERSION

PRIMARY_TEXT = "First 🌱 café e\u0301.\n\nSecond paragraph with words."
REPLACEMENT_TEXT = "Replacement 🚀 copy.\n\nDifferent length and boundaries."


def _utf16_boundaries(text: str) -> list[int]:
    """Every valid UTF-16 scalar boundary in `text`, including 0 and len."""
    encoded = text.encode("utf-16-le")
    units = len(encoded) // 2
    valid: list[int] = []
    for offset in range(units + 1):
        try:
            encoded[: offset * 2].decode("utf-16-le")
        except UnicodeDecodeError:
            continue
        valid.append(offset)
    return valid


def _mid_surrogate_offset(text: str) -> int:
    """Return an offset that splits a UTF-16 surrogate pair in `text`."""
    encoded = text.encode("utf-16-le")
    units = len(encoded) // 2
    for offset in range(1, units):
        try:
            encoded[: offset * 2].decode("utf-16-le")
        except UnicodeDecodeError:
            return offset
    raise AssertionError("Test text must include a non-BMP character")


class _AsyncHarness:
    """Owns a dedicated event loop, in-memory SQLite DB, and ASGI client."""

    def __init__(self) -> None:
        self._runner = asyncio.Runner()
        self.engine = create_async_engine("sqlite+aiosqlite://")
        self._runner.run(self._create_schema())
        self._maker = async_sessionmaker(self.engine, expire_on_commit=False)
        self.session: AsyncSession = self._maker()
        self.user = User(
            display_name="Stateful Listener",
            ai_consent_version=AI_DATA_SHARING_CONSENT_VERSION,
            ai_data_sharing_consented_at=utcnow(),
        )
        self.session.add(self.user)
        self._runner.run(self.session.commit())

        app = create_app()
        app.dependency_overrides[get_session] = lambda: self.session
        app.dependency_overrides[get_current_user] = lambda: self.user
        self.client = AsyncClient(transport=ASGITransport(app=app), base_url="http://test")

    async def _create_schema(self) -> None:
        async with self.engine.begin() as conn:
            await conn.run_sync(Base.metadata.create_all)

    def run(self, coro: Any) -> Any:
        return self._runner.run(coro)

    def close(self) -> None:
        async def _shutdown() -> None:
            await self.client.aclose()
            await self.session.close()
            await self.engine.dispose()

        self._runner.run(_shutdown())
        self._runner.close()


class PodcastProgressStateMachine(RuleBasedStateMachine):
    """Reference model for guarded podcast progress across grouped sibling copies."""

    def __init__(self) -> None:
        super().__init__()
        self.env = _AsyncHarness()
        self.primary_id, self.sibling_id = self.env.run(self._seed())

        # Oracle state matching docs/progress-sync.md
        self.position_seconds: float = 0.0
        self.completed: bool = False
        self.dismissed: bool = False
        self.next_request_num: int = 1
        self.live_receipts: dict[str, tuple[dict[str, Any], str]] = {}
        self.aged_receipt_ids: set[str] = set()
        self.purged_receipts: dict[str, dict[str, Any]] = {}

        initial = self.env.run(self._get_episode(self.primary_id))
        self.current_revision: str = initial["progress_revision"]
        self.seen_revisions: list[str] = [self.current_revision]

    async def _seed(self) -> tuple[int, int]:
        feed_a = Feed(url="https://stateful-a.test/feed", title="Show A", site_artwork_checked_at=utcnow())
        feed_b = Feed(url="https://stateful-b.test/feed", title="Show B", site_artwork_checked_at=utcnow())
        self.env.session.add_all([feed_a, feed_b])
        await self.env.session.flush()
        primary = Episode(
            feed=feed_a,
            guid="ep-a",
            title="Shared Episode",
            link="https://stateful.test/shared-episode",
            audio_url="https://stateful-a.test/ep.mp3",
            duration_seconds=3600,
        )
        sibling = Episode(
            feed=feed_b,
            guid="ep-b",
            title="Shared Episode",
            link="https://stateful.test/shared-episode",
            audio_url="https://stateful-b.test/ep.mp3",
            duration_seconds=3600,
        )
        self.env.session.add_all(
            [
                primary,
                sibling,
                Subscription(user_id=self.env.user.id, feed_id=feed_a.id),
                Subscription(user_id=self.env.user.id, feed_id=feed_b.id),
            ]
        )
        await self.env.session.commit()
        grouped = await self.env.client.put(f"/feeds/{feed_a.id}/sources/{feed_b.id}")
        assert grouped.status_code == 204
        return primary.id, sibling.id

    async def _get_episode(self, episode_id: int) -> dict[str, Any]:
        response = await self.env.client.get(f"/episodes/{episode_id}")
        assert response.status_code == 200
        return response.json()

    def _new_request_id(self) -> str:
        rid = f"pod-req-{self.next_request_num}"
        self.next_request_num += 1
        return rid

    def _record_revision(self, revision: str) -> None:
        self.current_revision = revision
        if revision not in self.seen_revisions:
            self.seen_revisions.append(revision)

    def _sync_current_revision(self) -> str:
        latest = self.env.run(self._get_episode(self.primary_id))
        self._record_revision(latest["progress_revision"])
        return self.current_revision

    @rule(
        seconds=st.floats(min_value=0.0, max_value=3600.0, allow_nan=False, allow_infinity=False).map(
            lambda x: round(x, 2)
        ),
        completed=st.booleans(),
    )
    def guarded_write_fresh(self, seconds: float, completed: bool) -> None:
        request_id = self._new_request_id()
        payload = {
            "request_id": request_id,
            "expected_revision": self.current_revision,
            "position_seconds": seconds,
            "completed": completed,
        }
        response = self.env.run(self.env.client.put(f"/episodes/{self.primary_id}/progress", json=payload))
        assert response.status_code == 200, response.text
        data = response.json()
        accepted_rev = data["accepted_revision"]
        assert accepted_rev == data["episode"]["progress_revision"]
        assert data["episode"]["position_seconds"] == seconds
        assert data["episode"]["completed"] is completed
        assert data["episode"]["dismissed"] is self.dismissed

        # A successful guarded write also purges receipts aged > 7 days.
        for expired_id in list(self.aged_receipt_ids):
            old = self.live_receipts.pop(expired_id, None)
            if old is not None:
                self.purged_receipts[expired_id] = old[0]
        self.aged_receipt_ids.clear()

        self.position_seconds = seconds
        self.completed = completed
        self.live_receipts[request_id] = (payload, accepted_rev)
        self._record_revision(accepted_rev)

    @precondition(lambda self: any(rev != self.current_revision for rev in self.seen_revisions))
    @rule(
        data=st.data(),
        seconds=st.floats(min_value=0.0, max_value=3600.0, allow_nan=False, allow_infinity=False).map(
            lambda x: round(x, 2)
        ),
        completed=st.booleans(),
    )
    def guarded_write_stale_rejected(self, data: st.DataObject, seconds: float, completed: bool) -> None:
        stale = data.draw(st.sampled_from([r for r in self.seen_revisions if r != self.current_revision]))
        payload = {
            "request_id": self._new_request_id(),
            "expected_revision": stale,
            "position_seconds": seconds,
            "completed": completed,
        }
        response = self.env.run(self.env.client.put(f"/episodes/{self.primary_id}/progress", json=payload))
        assert response.status_code == 409
        assert response.json()["detail"]["code"] == "progress_changed"

    @precondition(lambda self: bool(self.live_receipts))
    @rule(data=st.data())
    def retry_live_receipt_idempotent(self, data: st.DataObject) -> None:
        request_id = data.draw(st.sampled_from(sorted(self.live_receipts)))
        payload, original_accepted_rev = self.live_receipts[request_id]
        response = self.env.run(self.env.client.put(f"/episodes/{self.primary_id}/progress", json=payload))
        assert response.status_code == 200, response.text
        reply = response.json()
        assert reply["accepted_revision"] == original_accepted_rev
        assert reply["episode"]["progress_revision"] == self.current_revision
        assert reply["episode"]["position_seconds"] == self.position_seconds
        assert reply["episode"]["completed"] is self.completed
        assert reply["episode"]["dismissed"] is self.dismissed

    @precondition(lambda self: bool(self.live_receipts))
    @rule(
        data=st.data(),
        delta=st.floats(min_value=1.0, max_value=50.0, allow_nan=False, allow_infinity=False).map(
            lambda x: round(x, 2)
        ),
    )
    def reuse_request_id_mutated_rejected(self, data: st.DataObject, delta: float) -> None:
        request_id = data.draw(st.sampled_from(sorted(self.live_receipts)))
        payload, _ = self.live_receipts[request_id]
        mutated = payload | {"position_seconds": round(payload["position_seconds"] + delta, 2)}
        response = self.env.run(self.env.client.put(f"/episodes/{self.primary_id}/progress", json=mutated))
        assert response.status_code == 409

    @precondition(lambda self: bool(self.purged_receipts))
    @rule(data=st.data())
    def retry_purged_receipt_cannot_replay(self, data: st.DataObject) -> None:
        request_id = data.draw(st.sampled_from(sorted(self.purged_receipts)))
        payload = self.purged_receipts[request_id]
        if payload["expected_revision"] == self.current_revision:
            return
        response = self.env.run(self.env.client.put(f"/episodes/{self.primary_id}/progress", json=payload))
        assert response.status_code == 409
        assert response.json()["detail"]["code"] == "progress_changed"

    @rule(
        seconds=st.floats(min_value=0.0, max_value=3600.0, allow_nan=False, allow_infinity=False).map(
            lambda x: round(x, 2)
        ),
        completed=st.booleans(),
    )
    def legacy_position_write(self, seconds: float, completed: bool) -> None:
        response = self.env.run(
            self.env.client.put(
                f"/episodes/{self.primary_id}/position",
                json={"position_seconds": seconds, "completed": completed},
            )
        )
        assert response.status_code == 204
        self.position_seconds = seconds
        self.completed = completed
        self._sync_current_revision()

    @rule(
        target_sibling=st.booleans(),
        played=st.one_of(st.none(), st.booleans()),
        dismissed=st.one_of(st.none(), st.booleans()),
    )
    def file_episode_state(self, target_sibling: bool, played: bool | None, dismissed: bool | None) -> None:
        if played is None and dismissed is None:
            return
        body: dict[str, Any] = {}
        if played is not None:
            body["played"] = played
        if dismissed is not None:
            body["dismissed"] = dismissed
        episode_id = self.sibling_id if target_sibling else self.primary_id
        response = self.env.run(self.env.client.put(f"/episodes/{episode_id}/state", json=body))
        assert response.status_code == 204
        if played is not None:
            self.completed = played
            if not played:
                self.position_seconds = 0.0
        if dismissed is not None:
            self.dismissed = dismissed
        self._sync_current_revision()

    @precondition(lambda self: bool(self.live_receipts) and not self.aged_receipt_ids)
    @rule()
    def age_receipts_past_retention(self) -> None:
        async def _age() -> None:
            rows = list(await self.env.session.scalars(select(PodcastProgressReceipt)))
            for row in rows:
                row.created_at = utcnow() - timedelta(days=8)
            await self.env.session.commit()

        self.env.run(_age())
        self.aged_receipt_ids.update(self.live_receipts.keys())

    @invariant()
    def grouped_copies_and_receipts_match_oracle(self) -> None:
        primary = self.env.run(self._get_episode(self.primary_id))
        sibling = self.env.run(self._get_episode(self.sibling_id))
        for view in (primary, sibling):
            assert (view["position_seconds"] or 0.0) == self.position_seconds
            assert view["completed"] is self.completed
            assert view["dismissed"] is self.dismissed
        assert primary["progress_revision"] == self.current_revision

        async def _receipt_ids() -> set[str]:
            rows = list(await self.env.session.scalars(select(PodcastProgressReceipt.request_id)))
            return set(rows)

        assert self.env.run(_receipt_ids()) == set(self.live_receipts.keys())

    def teardown(self) -> None:
        self.env.close()


class ArticleProgressStateMachine(RuleBasedStateMachine):
    """Reference model for UTF-16 article bookmarks, legacy writes, filing, and text replacement."""

    def __init__(self) -> None:
        super().__init__()
        self.env = _AsyncHarness()
        self.article_id = self.env.run(self._seed())
        self.active_text = PRIMARY_TEXT
        self.valid_offsets = _utf16_boundaries(self.active_text)
        self.invalid_offset = _mid_surrogate_offset(self.active_text)
        self.replaced_once = False

        initial = self.env.run(self._get_text())["article_progress"]
        self.current_revision: str = initial["revision"]
        self.current_text_version: str = initial["text_version"]
        self.current_content_id: int | None = initial["content_id"]
        self.seen_revisions: list[str] = [self.current_revision]
        self.seen_text_versions: list[str] = [self.current_text_version]

        self.bookmark_offset: int | None = None
        self.completed: bool = False
        self.dismissed: bool = False
        self.next_request_num: int = 1
        self.live_receipts: dict[str, tuple[dict[str, Any], str]] = {}

    async def _seed(self) -> int:
        feed = Feed(url="https://stateful-articles.test/feed", title="Reading", site_artwork_checked_at=utcnow())
        self.env.session.add(feed)
        await self.env.session.flush()
        article = Episode(
            feed=feed,
            guid="art-1",
            title="Unicode Article",
            article_text=PRIMARY_TEXT,
            article_html="<p>Article</p>",
        )
        self.env.session.add_all([article, Subscription(user_id=self.env.user.id, feed_id=feed.id)])
        await self.env.session.commit()
        return article.id

    async def _get_text(self) -> dict[str, Any]:
        response = await self.env.client.get(f"/episodes/{self.article_id}/text")
        assert response.status_code == 200
        return response.json()

    async def _get_playback(self) -> dict[str, Any]:
        response = await self.env.client.get(f"/episodes/{self.article_id}/article-progress")
        assert response.status_code == 200
        return response.json()

    def _new_request_id(self) -> str:
        rid = f"art-req-{self.next_request_num}"
        self.next_request_num += 1
        return rid

    def _record_progress(self, progress: dict[str, Any]) -> None:
        self.current_revision = progress["revision"]
        self.current_text_version = progress["text_version"]
        self.current_content_id = progress["content_id"]
        if self.current_revision not in self.seen_revisions:
            self.seen_revisions.append(self.current_revision)
        if self.current_text_version not in self.seen_text_versions:
            self.seen_text_versions.append(self.current_text_version)

    def _sync_current_progress(self) -> None:
        progress = self.env.run(self._get_text())["article_progress"]
        assert progress is not None
        self._record_progress(progress)

    @rule(data=st.data(), completed=st.booleans())
    def guarded_bookmark_fresh(self, data: st.DataObject, completed: bool) -> None:
        offset = data.draw(st.sampled_from(self.valid_offsets))
        request_id = self._new_request_id()
        payload = {
            "request_id": request_id,
            "expected_revision": self.current_revision,
            "text_version": self.current_text_version,
            "content_id": self.current_content_id,
            "offset_utf16": offset,
            "completed": completed,
        }
        response = self.env.run(self.env.client.put(f"/episodes/{self.article_id}/article-progress", json=payload))
        assert response.status_code == 200, response.text
        reply = response.json()
        assert reply["accepted_revision"] == reply["progress"]["revision"]
        assert reply["progress"]["bookmark"] == {
            "text_version": self.current_text_version,
            "offset_utf16": offset,
        }
        assert reply["episode"]["completed"] is completed
        assert reply["episode"]["dismissed"] is self.dismissed

        self.bookmark_offset = offset
        self.completed = completed
        self.live_receipts[request_id] = (payload, reply["accepted_revision"])
        self._record_progress(reply["progress"])

    @precondition(lambda self: any(rev != self.current_revision for rev in self.seen_revisions))
    @rule(data=st.data(), completed=st.booleans())
    def guarded_bookmark_stale_rejected(self, data: st.DataObject, completed: bool) -> None:
        stale_rev = data.draw(st.sampled_from([r for r in self.seen_revisions if r != self.current_revision]))
        offset = data.draw(st.sampled_from(self.valid_offsets))
        payload = {
            "request_id": self._new_request_id(),
            "expected_revision": stale_rev,
            "text_version": self.current_text_version,
            "content_id": self.current_content_id,
            "offset_utf16": offset,
            "completed": completed,
        }
        response = self.env.run(self.env.client.put(f"/episodes/{self.article_id}/article-progress", json=payload))
        assert response.status_code == 409
        assert response.json()["detail"]["code"] == "progress_changed"

    @precondition(lambda self: bool(self.live_receipts))
    @rule(data=st.data())
    def retry_live_bookmark_idempotent(self, data: st.DataObject) -> None:
        request_id = data.draw(st.sampled_from(sorted(self.live_receipts)))
        payload, original_accepted_rev = self.live_receipts[request_id]
        response = self.env.run(self.env.client.put(f"/episodes/{self.article_id}/article-progress", json=payload))
        assert response.status_code == 200, response.text
        reply = response.json()
        assert reply["accepted_revision"] == original_accepted_rev
        assert reply["progress"]["revision"] == self.current_revision
        assert reply["episode"]["completed"] is self.completed
        assert reply["episode"]["dismissed"] is self.dismissed

    @precondition(lambda self: bool(self.live_receipts))
    @rule(data=st.data())
    def reuse_bookmark_request_id_mutated_rejected(self, data: st.DataObject) -> None:
        request_id = data.draw(st.sampled_from(sorted(self.live_receipts)))
        payload, _ = self.live_receipts[request_id]
        mutated = payload | {"completed": not payload["completed"]}
        response = self.env.run(self.env.client.put(f"/episodes/{self.article_id}/article-progress", json=mutated))
        assert response.status_code == 409

    @rule()
    def invalid_utf16_boundary_rejected(self) -> None:
        payload = {
            "request_id": self._new_request_id(),
            "expected_revision": self.current_revision,
            "text_version": self.current_text_version,
            "content_id": self.current_content_id,
            "offset_utf16": self.invalid_offset,
            "completed": False,
        }
        response = self.env.run(self.env.client.put(f"/episodes/{self.article_id}/article-progress", json=payload))
        assert response.status_code == 422

    @rule(
        seconds=st.floats(min_value=0.0, max_value=900.0, allow_nan=False, allow_infinity=False).map(
            lambda x: round(x, 2)
        ),
        completed=st.booleans(),
        content_mode=st.sampled_from(["current", "omitted", "wrong"]),
    )
    def legacy_seconds_write(self, seconds: float, completed: bool, content_mode: str) -> None:
        payload: dict[str, Any] = {"position_seconds": seconds, "completed": completed}
        if content_mode == "current" and self.current_content_id is not None:
            payload["content_id"] = self.current_content_id
        elif content_mode == "wrong":
            payload["content_id"] = (self.current_content_id or 0) + 999

        response = self.env.run(self.env.client.put(f"/episodes/{self.article_id}/position", json=payload))
        if content_mode == "wrong":
            assert response.status_code == 409
            return

        assert response.status_code == 204
        if content_mode == "omitted" and self.current_content_id is not None:
            # Older clients that omit content_id must not clobber a saved snapshot's progress.
            return

        # Matching legacy seconds supersede any earlier text bookmark so old clients aren't masked.
        self.bookmark_offset = None
        self.completed = completed
        self._sync_current_progress()

    @rule(
        played=st.one_of(st.none(), st.booleans()),
        dismissed=st.one_of(st.none(), st.booleans()),
    )
    def file_article_state(self, played: bool | None, dismissed: bool | None) -> None:
        if played is None and dismissed is None:
            return
        body: dict[str, Any] = {}
        if played is not None:
            body["played"] = played
        if dismissed is not None:
            body["dismissed"] = dismissed
        response = self.env.run(self.env.client.put(f"/episodes/{self.article_id}/state", json=body))
        assert response.status_code == 204
        if played is not None:
            self.completed = played
            if not played:
                self.bookmark_offset = None
        if dismissed is not None:
            self.dismissed = dismissed
        self._sync_current_progress()

    @precondition(lambda self: not self.replaced_once)
    @rule()
    def replace_saved_article_text(self) -> None:
        async def _replace() -> None:
            content = ArticleContent(
                episode_id=self.article_id,
                owner_user_id=self.env.user.id,
                title="Replaced Article",
                text=REPLACEMENT_TEXT,
                html="<p>Replacement</p>",
                digest="stateful-replacement",
                source="browser",
            )
            self.env.session.add(content)
            await self.env.session.flush()
            self.env.session.add(
                SavedArticle(
                    user_id=self.env.user.id,
                    episode_id=self.article_id,
                    content_id=content.id,
                    saved_at=utcnow(),
                )
            )
            await self.env.session.commit()

        self.env.run(_replace())
        self.replaced_once = True
        self.active_text = REPLACEMENT_TEXT
        self.valid_offsets = _utf16_boundaries(self.active_text)
        self.invalid_offset = _mid_surrogate_offset(self.active_text)
        # Old text's bookmark cannot carry over onto a different text_version.
        self.bookmark_offset = None
        self._sync_current_progress()

    @invariant()
    def text_playback_and_episode_views_agree_with_oracle(self) -> None:
        text_progress = self.env.run(self._get_text())["article_progress"]
        playback = self.env.run(self._get_playback())
        assert text_progress == playback["progress"]
        assert text_progress["revision"] == self.current_revision
        assert text_progress["text_version"] == self.current_text_version
        assert text_progress["content_id"] == self.current_content_id

        expected_bookmark = (
            {"text_version": self.current_text_version, "offset_utf16": self.bookmark_offset}
            if self.bookmark_offset is not None
            else None
        )
        assert text_progress["bookmark"] == expected_bookmark
        assert playback["episode"]["completed"] is self.completed
        assert playback["episode"]["dismissed"] is self.dismissed

        async def _receipt_ids() -> set[str]:
            rows = list(await self.env.session.scalars(select(ArticleProgressReceipt.request_id)))
            return set(rows)

        assert self.env.run(_receipt_ids()) == set(self.live_receipts.keys())

    def teardown(self) -> None:
        self.env.close()


TestPodcastProgressStateful = PodcastProgressStateMachine.TestCase
TestPodcastProgressStateful.settings = hypothesis_settings(
    max_examples=20,
    stateful_step_count=18,
    deadline=None,
)

TestArticleProgressStateful = ArticleProgressStateMachine.TestCase
TestArticleProgressStateful.settings = hypothesis_settings(
    max_examples=20,
    stateful_step_count=18,
    deadline=None,
)
