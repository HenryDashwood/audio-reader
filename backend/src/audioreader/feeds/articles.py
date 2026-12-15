"""Article content for episodes that are written pieces, not audio.

Two shapes of the same article come out of here: speech-ready paragraphs for
the player, and sanitised HTML for the reader — headings, emphasis, links and
images, none of which survive the trip to speech. They are derived from one
extraction and cached together, so opening an article and listening to it cost
one fetch between them rather than one each.

The feed's own <content:encoded> is preferred: Substack and most personal
blogs ship the full article there, with its markup intact. Feeds that only
carry a summary fall back to fetching the article page and extracting its body
with trafilatura.
"""

import logging
import re

from lxml import etree  # ty: ignore[unresolved-import] -- compiled extension without stubs.
from sqlalchemy import update
from sqlalchemy.ext.asyncio import AsyncSession

from audioreader.feeds.extraction import extract, subscription_cutoff
from audioreader.feeds.extraction import sanitised as sanitised
from audioreader.feeds.fetcher import MAX_ARTICLE_BYTES, FeedFetchError, fetch_public_bytes
from audioreader.latex import with_mathml
from audioreader.models import Episode, PlaybackPosition
from audioreader.text import article_text, text_version, word_count

logger = logging.getLogger(__name__)

#: Feed content shorter than this is treated as a teaser, not the article:
#: summary-only feeds typically ship a sentence or two, full-content feeds
#: thousands of characters. Measured on the text, not the markup, so a
#: paragraph wrapped in a div-per-word template is still a teaser.
FULL_TEXT_THRESHOLD = 600
PAGE_EXTRACTION_VERSION = 2


def _explicit_preview(text: str) -> bool:
    return subscription_cutoff(text) or bool(
        re.search(
            r"(?:^|\s)(?:continue reading|read more|read (?:the )?full (?:article|post)|view full post)"
            r"[. …→»›!]*$|\[(?:…|\.\.\.)\]$",
            text[-100:],
            re.I,
        )
    )


def _needs_page(text: str) -> bool:
    return len(text) < FULL_TEXT_THRESHOLD or _explicit_preview(text)


def _is_cached_feed_fallback(episode: Episode) -> bool:
    """Whether an earlier failed page extraction was saved as an article.

    A summary-only feed has no body of its own. Older versions fell back to
    its description when the linked page could not be fetched, then cached
    that teaser as though extraction had succeeded. Match the exact stored
    shapes rather than every short article: genuinely brief pieces still
    deserve a stable cache.
    """
    if not (episode.link and episode.article_text):
        return False
    if subscription_cutoff(episode.article_text):
        return True
    if _explicit_preview(episode.article_text) and episode.article_text == article_text(
        sanitised(episode.content_html)
    ):
        return True
    fallback_html = sanitised(episode.description)
    return bool(
        fallback_html
        and episode.article_text == article_text(fallback_html)
        and (episode.article_html is None or episode.article_html == fallback_html)
    )


def known_word_count(episode: Episode) -> int | None:
    """The article's word count when the full body is already available.

    A short feed body with a link is usually a teaser. Calling its handful of
    words the article's length would be worse than omitting the count until
    the full page has been extracted. Articles embedded in full, articles
    already cached after opening, and linkless pieces can all be counted
    without another network request.
    """
    if episode.article_text and not _is_cached_feed_fallback(episode):
        return word_count(episode.article_text) or None

    text = article_text(sanitised(episode.content_html))
    if episode.link and _needs_page(text):
        return None
    if not text:
        text = article_text(sanitised(episode.description))
    return word_count(text) or None


async def _extend_bookmarks(session: AsyncSession, episode_id: int, old: str, new: str) -> None:
    # Exact prefix extension keeps every existing UTF-16 offset valid.
    # Saved snapshots have their own immutable text and version.
    await session.execute(
        update(PlaybackPosition)
        .where(
            PlaybackPosition.episode_id == episode_id,
            PlaybackPosition.content_id.is_(None),
            PlaybackPosition.article_text_version == text_version(old),
        )
        .values(article_text_version=text_version(new), updated_at=PlaybackPosition.updated_at)
    )


async def content_for(session: AsyncSession, episode: Episode, *, commit: bool = True) -> tuple[str, str | None]:
    """The article as (speech-ready text, HTML ready to show), or ("", None).

    Caches on first success. Failures are not cached, so a page that was
    temporarily down is retried on the next request.
    """
    cached_feed_fallback = _is_cached_feed_fallback(episode)
    source = sanitised(episode.content_html)
    embedded = article_text(source)
    page_url = episode.link if _needs_page(embedded) else None
    historical = episode.article_text if not cached_feed_fallback else None
    recheck = page_url and (episode.article_extraction_version or 0) < PAGE_EXTRACTION_VERSION
    if historical and episode.article_html and not recheck:
        # Restore stripped players from the original feed only when its prose
        # still matches the immutable narration/bookmarks exactly.
        if (
            "<iframe" in source
            and "<iframe" not in episode.article_html
            and article_text(source) == episode.article_text
        ):
            episode.article_html = source
            if commit:
                await session.commit()
            else:
                await session.flush()
        return historical, rendered(episode.article_html)

    html = source
    page_body_won = False
    if page_url:
        fetched = await _extract_from_page(page_url)
        fetched_text = article_text(fetched)
        if historical and episode.article_html:
            # Never evict a usable copy on a transient error or a paywall.
            if not fetched or len(fetched_text) < len(historical):
                return historical, rendered(episode.article_html)
            html = episode.article_html
        if fetched and len(fetched_text) > len(embedded):
            page_body_won = True
            episode.article_extraction_version = PAGE_EXTRACTION_VERSION
            if historical and fetched_text.startswith(historical + "\n\n"):
                await _extend_bookmarks(session, episode.id, historical, fetched_text)
                historical = None
            if not historical or not episode.article_html:
                html = fetched
    if not article_text(html):
        html = sanitised(episode.description)

    # Keep historical narration unless we proved an append-only repair or
    # recovered a page for a previously cached feed teaser.
    text = historical if page_body_won else episode.article_text
    text = text or article_text(html)
    if not text:
        return "", None

    # A linked teaser is useful for this response, but it is not a successful
    # extraction. Leaving it uncached makes the next request retry the page.
    # Existing poisoned rows remain recognisable by the early check above and
    # heal themselves as soon as a later fetch succeeds.
    cacheable = not page_url or page_body_won
    if cacheable:
        episode.article_text = text
        episode.article_html = html or None
        if commit:
            await session.commit()
        else:
            await session.flush()
    return text, rendered(html or None)


async def text_for(session: AsyncSession, episode: Episode) -> str | None:
    """Just the spoken text, for callers that never show anything."""
    text, _ = await content_for(session, episode)
    return text or None


def rendered(html: str | None) -> str | None:
    """The stored article as the reader should see it, with its LaTeX set as
    MathML.

    Done on the way out rather than on the way in, so that a formula the
    converter learns to handle next month also fixes the articles already
    cached — and so the spoken text, which is derived once and then frozen
    against the position she has saved, is left exactly as it was.

    The conversion's own output goes back through the allowlist: it is
    assembled from whatever a blog wrote between two dollar signs, and the
    converter passes markup in that text straight through.
    """
    if not html:
        return None
    maths = with_mathml(html)
    # No formulas: the stored markup has already been through the allowlist.
    return html if maths == html else sanitised(maths) or None


async def _extract_from_page(url: str) -> str | None:
    try:
        raw, final_url = await fetch_public_bytes(url, max_bytes=MAX_ARTICLE_BYTES)
        html = raw.decode("utf-8", errors="replace")
    except FeedFetchError as exc:
        logger.warning("could not fetch article page (%s)", type(exc).__name__)
        return None

    try:
        extracted, _ = extract(html, url=final_url)
    except etree.ParserError, ValueError:
        return None
    return extracted or None
