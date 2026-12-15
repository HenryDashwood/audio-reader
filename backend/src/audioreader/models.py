import uuid
from datetime import UTC, datetime

from sqlalchemy import (
    DateTime,
    ForeignKey,
    LargeBinary,
    MetaData,
    Text,
    UniqueConstraint,
    Uuid,
    event,
    false,
    func,
    or_,
)
from sqlalchemy.orm import DeclarativeBase, Mapped, mapped_column, relationship

from audioreader.text import search_key, strip_html

# Deterministic constraint names so Alembic autogenerate produces stable,
# reviewable diffs instead of Postgres-invented names.
NAMING_CONVENTION = {
    "ix": "ix_%(column_0_label)s",
    "uq": "uq_%(table_name)s_%(column_0_N_name)s",
    "ck": "ck_%(table_name)s_%(constraint_name)s",
    "fk": "fk_%(table_name)s_%(column_0_name)s_%(referred_table_name)s",
    "pk": "pk_%(table_name)s",
}


class Base(DeclarativeBase):
    metadata = MetaData(naming_convention=NAMING_CONVENTION)


FEED_SOURCE_RSS = "rss"
FEED_SOURCE_EMAIL = "email"

APPROVAL_PENDING = "pending"
APPROVAL_APPROVED = "approved"
APPROVAL_BLOCKED = "blocked"
#: She followed it and then left. Kept, issues and all, for a while: she may
#: come back, and the sender may not have listened.
APPROVAL_LEFT = "left"


class Feed(Base):
    __tablename__ = "feeds"

    id: Mapped[int] = mapped_column(primary_key=True)
    url: Mapped[str] = mapped_column(unique=True)
    # Private RSS rows have an opaque `url` identity. Only this account-owned
    # field is fetched; it must never become a shared alias or discovery key.
    private_fetch_url: Mapped[str | None] = mapped_column(Text)
    title: Mapped[str]
    #: Where items come from. "rss" feeds are fetched from `url` by the
    #: poller (from private_fetch_url for account-owned RSS). "email" feeds are one
    #: listener's newsletter, delivered to her inbound address; `url` is then
    #: only an identifier, never fetched, and the feed is hers alone.
    source: Mapped[str] = mapped_column(default=FEED_SOURCE_RSS, server_default=FEED_SOURCE_RSS)
    #: Set for email and private RSS feeds. Nobody
    #: else can see, subscribe to, or search it.
    owner_user_id: Mapped[uuid.UUID | None] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    #: Email feeds only. A sender's first message makes a "pending" feed that
    #: waits for her to say yes; "approved" once she has followed it;
    #: "blocked" when she said no, after which its mail is dropped unread;
    #: "left" when she stopped following it, which keeps what it sent for a
    #: while and makes its next message a fresh question.
    approval: Mapped[str | None]
    #: Email feeds only: how the sender says to stop, from its latest
    #: message's List-Unsubscribe headers. The https address, and the
    #: List-Unsubscribe-Post value when it takes a one-click POST (RFC 8058).
    unsubscribe_url: Mapped[str | None] = mapped_column(Text)
    unsubscribe_post: Mapped[str | None]
    #: When the sender was last asked to stop, and when it last accepted the
    #: request. A left or blocked sender not yet told is asked again by the
    #: poll loop's sweep, once a day, until it accepts.
    stop_tried_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    stop_told_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    #: Email feeds only: its latest issue came by way of another inbox, so
    #: the subscription is that inbox's, and the sender is never asked to
    #: stop on her behalf — she would lose the subscription there.
    forwarded: Mapped[bool] = mapped_column(default=False, server_default=false())
    #: For a newsletter: the shared RSS feed of the same publication, which
    #: lends it artwork, a blurb and an archive. Never set on a fetched feed.
    companion_feed_id: Mapped[int | None] = mapped_column(ForeignKey("feeds.id", ondelete="SET NULL"))
    #: When a companion was last looked for, so a newsletter without a feed
    #: is not searched for on every pass.
    companion_checked_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    #: The newsletter's cursor into its companion, like a subscription's: the
    #: companion's posts at or below it were the archive when the two were
    #: linked, or when she last cleared Latest, and stay off that list.
    companion_latest_after_episode_id: Mapped[int | None]
    description: Mapped[str | None] = mapped_column(Text)
    image_url: Mapped[str | None]
    site_url: Mapped[str | None]
    # Kept separate from publisher-declared feed artwork so a later poll can
    # remove or replace the declared image without losing this fallback.
    site_image_url: Mapped[str | None]
    # Website metadata is a fallback only. Remembering the last attempt lets
    # old feeds gain artwork without re-fetching image-less homepages on every
    # fifteen-minute feed poll.
    site_artwork_checked_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    # Only bumped by a successful poll, so it doubles as "how stale is this".
    last_polled_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    # A feed that has moved or died otherwise fails silently forever: the poll
    # pass logs a line nobody reads and the show simply stops getting episodes.
    # Counting failures makes that visible in the API, and to the listener.
    consecutive_failures: Mapped[int] = mapped_column(default=0, server_default="0")
    last_error: Mapped[str | None] = mapped_column(Text)
    # Retry time after a 429 or a failed on-demand refresh: all refresh paths
    # leave the feed alone until then. Cleared by the next successful poll.
    throttled_until: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    # Cache validators make a large but unchanged feed a cheap 304 rather than
    # another full download and parse every fifteen minutes.
    etag: Mapped[str | None] = mapped_column(Text)
    last_modified: Mapped[str | None] = mapped_column(Text)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), server_default=func.now())

    episodes: Mapped[list[Episode]] = relationship(back_populates="feed", passive_deletes=True)
    aliases: Mapped[list[FeedAlias]] = relationship(back_populates="feed", passive_deletes=True)


class FeedAlias(Base):
    """An old, redirected or discovery URL that identifies one canonical feed."""

    __tablename__ = "feed_aliases"

    id: Mapped[int] = mapped_column(primary_key=True)
    url: Mapped[str] = mapped_column(unique=True)
    feed_id: Mapped[int] = mapped_column(ForeignKey("feeds.id", ondelete="CASCADE"))
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), server_default=func.now())

    feed: Mapped[Feed] = relationship(back_populates="aliases")


class Episode(Base):
    __tablename__ = "episodes"
    __table_args__ = (UniqueConstraint("feed_id", "guid"),)

    id: Mapped[int] = mapped_column(primary_key=True)
    feed_id: Mapped[int | None] = mapped_column(ForeignKey("feeds.id", ondelete="SET NULL"))
    # Exact normalized web identity; populated for standalone captures only.
    canonical_url: Mapped[str | None] = mapped_column(Text, unique=True)
    guid: Mapped[str]
    title: Mapped[str]
    description: Mapped[str | None] = mapped_column(Text)
    content_html: Mapped[str | None] = mapped_column(Text)
    # Who wrote it. Falls back to the channel's own author at parse time and
    # is NULL for the many feeds that name nobody; the reader's source line
    # uses the containing feed's title instead.
    author: Mapped[str | None]
    # Speech-ready text for an article, extracted lazily on first read and
    # cached here so replaying does not refetch the page.
    article_text: Mapped[str | None] = mapped_column(Text)
    # The same article as sanitised HTML, for reading on screen: headings,
    # emphasis, links and images, none of which survive the trip to speech.
    # Extracted alongside article_text, from the same fetch.
    article_html: Mapped[str | None] = mapped_column(Text)
    article_extraction_version: Mapped[int | None]
    # Title and description folded down to plain lower-case words, so a spoken
    # phrase can be matched against a back catalogue that a recency window
    # never reaches. Written once at ingest: SQL has no portable way to strip
    # accents, and this runs on every spoken command. See text.search_key.
    group_text_length: Mapped[int | None]
    search_text: Mapped[str | None] = mapped_column(Text)
    audio_url: Mapped[str | None]
    duration_seconds: Mapped[int | None]
    published_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    link: Mapped[str | None]
    image_url: Mapped[str | None]
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), server_default=func.now())

    feed: Mapped[Feed | None] = relationship(back_populates="episodes")


class ArticleContent(Base):
    """Immutable sanitized capture. Private bodies never enter Episode's shared fields."""

    __tablename__ = "article_contents"
    id: Mapped[int] = mapped_column(primary_key=True)
    episode_id: Mapped[int] = mapped_column(ForeignKey("episodes.id", ondelete="CASCADE"), index=True)
    owner_user_id: Mapped[uuid.UUID | None] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    title: Mapped[str]
    # Browser metadata belongs to this owner's snapshot, never the shared episode.
    image_url: Mapped[str | None]
    text: Mapped[str] = mapped_column(Text)
    html: Mapped[str] = mapped_column(Text)
    digest: Mapped[str]
    source: Mapped[str]
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), server_default=func.now())


class SavedArticle(Base):
    """Per-user selection. Un-saving retains the pin for playback restoration."""

    __tablename__ = "saved_articles"
    user_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), primary_key=True)
    episode_id: Mapped[int] = mapped_column(ForeignKey("episodes.id", ondelete="CASCADE"), primary_key=True)
    content_id: Mapped[int | None] = mapped_column(ForeignKey("article_contents.id", ondelete="SET NULL"))
    saved_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    capture_error: Mapped[str | None]
    content: Mapped[ArticleContent | None] = relationship()


class User(Base):
    __tablename__ = "users"

    # sqlalchemy.Uuid works on both Postgres (native uuid) and the SQLite test
    # database (stored as text), unlike the postgresql dialect's UUID type.
    id: Mapped[uuid.UUID] = mapped_column(Uuid, primary_key=True, default=uuid.uuid4)
    # An opaque label for operational telemetry. It is deliberately unrelated
    # to the account id and never leaves the backend except as a Logfire
    # attribute. Deleting the account destroys the only mapping between the
    # two, while a later account made with the same Apple identity receives a
    # new value.
    telemetry_id: Mapped[uuid.UUID] = mapped_column(Uuid, unique=True, default=uuid.uuid4)
    display_name: Mapped[str | None]
    email: Mapped[str | None]
    #: The local part of her private newsletter address. Null until she first
    #: asks for it.
    inbound_token: Mapped[str | None] = mapped_column(unique=True)
    # Versioned because a material change to what is shared needs a fresh
    # affirmative choice, not a reinterpretation of an old one.
    ai_consent_version: Mapped[int | None]
    ai_data_sharing_consented_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    ai_data_sharing_withdrawn_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    pdf_consent_version: Mapped[int | None]
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), server_default=func.now())

    identities: Mapped[list[UserIdentity]] = relationship(back_populates="user", cascade="all, delete-orphan")


class FeatureFlag(Base):
    __tablename__ = "feature_flags"

    key: Mapped[str] = mapped_column(primary_key=True)
    description: Mapped[str]
    default_enabled: Mapped[bool] = mapped_column(default=False, server_default=false())


class UserFeatureFlag(Base):
    __tablename__ = "user_feature_flags"

    user_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), primary_key=True)
    flag_key: Mapped[str] = mapped_column(ForeignKey("feature_flags.key", ondelete="CASCADE"), primary_key=True)
    enabled: Mapped[bool]


class NewsletterInboxAlias(Base):
    """Keep a combined account's old address and private feed namespace working."""

    __tablename__ = "newsletter_inbox_aliases"
    token: Mapped[str] = mapped_column(primary_key=True)
    user_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    namespace_user_id: Mapped[uuid.UUID] = mapped_column(Uuid)


class UserIdentity(Base):
    """A sign-in provider's stable subject for a user.

    Separate from users so one account can later hold both an Apple and a
    Google identity when the Android app arrives.
    """

    __tablename__ = "user_identities"
    __table_args__ = (UniqueConstraint("provider", "provider_subject"),)

    id: Mapped[int] = mapped_column(primary_key=True)
    user_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"))
    provider: Mapped[str]  # "apple" or "google"
    provider_subject: Mapped[str]
    email: Mapped[str | None]
    # Kept solely so the grant can be revoked with the provider when she
    # deletes her account. Encrypted at rest (see secrets_store); null when the
    # deployment has no Apple key configured, or the exchange failed.
    refresh_token: Mapped[str | None] = mapped_column(Text)
    # Native App ID or web Services ID that issued the grant. Legacy null means native.
    refresh_token_client_id: Mapped[str | None]
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), server_default=func.now())

    user: Mapped[User] = relationship(back_populates="identities")


class AppleBrowserFlow(Base):
    """Five-minute browser handoff. Only the initiating app has the completion proof."""

    __tablename__ = "apple_browser_flows"
    state_hash: Mapped[str] = mapped_column(primary_key=True)
    challenge: Mapped[str]
    nonce: Mapped[str]
    return_scheme: Mapped[str]
    user_id: Mapped[uuid.UUID | None] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"))
    session_hash: Mapped[str | None]
    expires_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), index=True)
    # A one-time Apple code encrypted at rest, never returned to the browser/app.
    authorization_code: Mapped[str | None] = mapped_column(Text)
    outcome: Mapped[str | None]  # ready, cancelled, or failed


class AuthSession(Base):
    """An opaque bearer token, stored only as its SHA-256 hash."""

    __tablename__ = "sessions"

    token_hash: Mapped[str] = mapped_column(primary_key=True)
    user_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"))
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), server_default=func.now())
    last_used_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    revoked_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))

    user: Mapped[User] = relationship()


class Subscription(Base):
    __tablename__ = "subscriptions"
    __table_args__ = (UniqueConstraint("user_id", "feed_id"),)

    id: Mapped[int] = mapped_column(primary_key=True)
    user_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"))
    feed_id: Mapped[int] = mapped_column(ForeignKey("feeds.id", ondelete="CASCADE"))
    # Explicit, per-listener grouping. Every source retains its subscription
    # and inbox cursor; only the root is displayed in the library.
    group_feed_id: Mapped[int | None] = mapped_column(ForeignKey("feeds.id", ondelete="SET NULL"), index=True)
    # The Latest screen is an inbox, not the show's archive. Episodes at or
    # below this cursor were already present when the listener subscribed —
    # or when she last cleared Latest — and stay available on the show's page
    # without being poured into that inbox. Null is the legacy state so an
    # upgrade does not silently clear anybody's existing list.
    latest_after_episode_id: Mapped[int | None]
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), server_default=func.now())

    feed: Mapped[Feed] = relationship(foreign_keys=[feed_id])


class PlaybackPosition(Base):
    # Composite primary key: the natural key is (user, episode), and having no
    # surrogate id makes upsert a plain session.get-then-set.
    #
    # Despite the name, this is everything the listener has done with an
    # episode, not only where she got to: whether she considers it heard, and
    # whether she has asked not to be offered it again.
    __tablename__ = "playback_positions"

    user_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), primary_key=True)
    episode_id: Mapped[int] = mapped_column(ForeignKey("episodes.id", ondelete="CASCADE"), primary_key=True)
    position_seconds: Mapped[float]
    content_id: Mapped[int | None] = mapped_column(ForeignKey("article_contents.id", ondelete="SET NULL"))
    article_text_version: Mapped[str | None]
    article_offset_utf16: Mapped[int | None]
    completed: Mapped[bool] = mapped_column(default=False)
    #: She has asked for this one to go, without having heard it. Kept apart
    #: from `completed` deliberately: both take an episode out of the feed, but
    #: only one of them is a claim about what she has listened to, and a list
    #: that says she played something she never played is a list she cannot
    #: trust. Nothing else can tell them apart afterwards — an episode skipped
    #: and an episode finished look identical from a position alone.
    dismissed: Mapped[bool] = mapped_column(default=False, server_default=false())
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), server_default=func.now(), onupdate=func.now()
    )


class InboundMessage(Base):
    """One email as it arrived, kept briefly.

    The issue itself lives on as an episode. The raw bytes are kept for a
    short window so that a message the parser failed on, or one the cleaner
    mishandled, can be processed again once the code is fixed — and then
    dropped, because they are her mail and not the app's to keep.
    """

    __tablename__ = "inbound_messages"

    id: Mapped[int] = mapped_column(primary_key=True)
    user_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"))
    feed_id: Mapped[int | None] = mapped_column(ForeignKey("feeds.id", ondelete="SET NULL"))
    episode_id: Mapped[int | None] = mapped_column(ForeignKey("episodes.id", ondelete="SET NULL"))
    message_id: Mapped[str]
    raw: Mapped[bytes | None] = mapped_column(LargeBinary)
    raw_size: Mapped[int]
    #: Why no episode came of it, when none did.
    error: Mapped[str | None] = mapped_column(Text)
    received_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), server_default=func.now(), index=True)


class NewsletterSignup(Base):
    """A newsletter the app signed her address up to, on her say-so.

    Kept so that what the newsletter sends back can be recognised: its
    confirmation email is answered for her, and its first issue goes
    straight into Following rather than waiting for an approval she has
    already given by asking.
    """

    __tablename__ = "newsletter_signups"

    id: Mapped[int] = mapped_column(primary_key=True)
    user_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    site_url: Mapped[str]
    publication: Mapped[str]
    platform: Mapped[str]
    #: Set before submission and cleared once the publisher acknowledges it.
    awaiting_response: Mapped[bool] = mapped_column(default=False, server_default=false())
    #: Domains and addresses its mail may come from, comma-separated.
    expected_senders: Mapped[str] = mapped_column(Text)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), server_default=func.now())
    #: When its confirmation link was followed, if it sent one.
    confirmed_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    #: When its first message arrived and became a followed feed.
    completed_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    feed_id: Mapped[int | None] = mapped_column(ForeignKey("feeds.id", ondelete="SET NULL"))


def utcnow() -> datetime:
    return datetime.now(UTC)


#: What the app can play: episode audio, or article text it reads aloud.
#: Mirrors the has_text fallback chain in feeds/articles.py.
PLAYABLE_EPISODE = or_(
    Episode.audio_url.is_not(None),
    Episode.article_text.is_not(None),
    Episode.content_html.is_not(None),
    Episode.link.is_not(None),
    Episode.description.is_not(None),
)


@event.listens_for(Episode, "before_insert")
@event.listens_for(Episode, "before_update")
def _fill_search_text(_mapper, _connection, episode: Episode) -> None:
    """Keep the folded search column in step with the title and description.

    Done here rather than at each call site so that no code path — poller,
    first ingest, a fixture, a backfill script — can insert an episode that
    the spoken search cannot see. An episode missing from that index is an
    episode she can never ask for by name.
    """
    episode.group_text_length = len(strip_html(episode.content_html or episode.description))
    episode.search_text = search_key(episode.title, episode.description)


class VoiceClarification(Base):
    """Account-scoped, expiring continuation; claiming precedes any side effect."""

    __tablename__ = "voice_clarifications"
    id: Mapped[str] = mapped_column(primary_key=True)
    user_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    expires_at: Mapped[datetime] = mapped_column(DateTime(timezone=True))
    payload: Mapped[str] = mapped_column(Text)
    consumed: Mapped[bool] = mapped_column(default=False, server_default=false())


class VoiceCommandReceipt(Base):
    """Durable claim: a retry never repeats a possibly committed action."""

    __tablename__ = "voice_command_receipts"
    user_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), primary_key=True)
    request_id: Mapped[str] = mapped_column(primary_key=True)
    fingerprint: Mapped[str]
    cancel_requested: Mapped[bool] = mapped_column(default=False, server_default=false())
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
    result_json: Mapped[str | None] = mapped_column(Text)


class PodcastProgressReceipt(Base):
    """Committed in the same transaction as a guarded podcast position."""

    __tablename__ = "podcast_progress_receipts"
    accepted_revision: Mapped[str]
    user_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), primary_key=True)
    request_id: Mapped[str] = mapped_column(primary_key=True)
    fingerprint: Mapped[str]
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)


class ArticleProgressReceipt(Base):
    """Acknowledges one exact text bookmark without replaying it after a lost reply."""

    __tablename__ = "article_progress_receipts"
    user_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), primary_key=True)
    request_id: Mapped[str] = mapped_column(primary_key=True)
    fingerprint: Mapped[str]
    accepted_revision: Mapped[str]
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)


class VoiceUndo(Base):
    __tablename__ = "voice_undo"
    user_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), primary_key=True)
    payload: Mapped[str] = mapped_column(Text)


class SubscriptionImport(Base):
    __tablename__ = "subscription_imports"
    __table_args__ = (UniqueConstraint("user_id", "request_id"),)

    id: Mapped[str] = mapped_column(primary_key=True, default=lambda: str(uuid.uuid4()))
    user_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    # Non-null only while active; a database constraint serializes starts across replicas.
    active_user: Mapped[str | None] = mapped_column(unique=True)
    status: Mapped[str] = mapped_column(default="draft")
    request_id: Mapped[str | None]
    fingerprint: Mapped[str | None]
    retry_of: Mapped[str | None]
    duplicates: Mapped[int] = mapped_column(default=0)
    folders: Mapped[bool] = mapped_column(default=False)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
    expires_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), index=True)
    updated_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)


class SubscriptionImportItem(Base):
    __tablename__ = "subscription_import_items"

    id: Mapped[int] = mapped_column(primary_key=True)
    job_id: Mapped[str] = mapped_column(ForeignKey("subscription_imports.id", ondelete="CASCADE"), index=True)
    ordinal: Mapped[int]
    title: Mapped[str]
    host: Mapped[str]
    url: Mapped[str | None] = mapped_column(Text)
    status: Mapped[str]
    message: Mapped[str | None]
    selected: Mapped[bool] = mapped_column(default=False)
    retryable: Mapped[bool] = mapped_column(default=False)
    attempts: Mapped[int] = mapped_column(default=0)
    next_attempt_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
    feed_id: Mapped[int | None] = mapped_column(ForeignKey("feeds.id", ondelete="SET NULL"))


class SubscriptionImportLease(Base):
    """One paced import fetch across the deployment, independent of API replicas."""

    __tablename__ = "subscription_import_lease"
    id: Mapped[int] = mapped_column(primary_key=True)
    token: Mapped[str]
    until: Mapped[datetime] = mapped_column(DateTime(timezone=True))


class PDFDocument(Base):
    """Private beta inputs and durable conversion receipts; blobs never enter catalogue rows."""

    __tablename__ = "pdf_documents"
    __table_args__ = (UniqueConstraint("user_id", "identity"),)
    id: Mapped[str] = mapped_column(primary_key=True)
    user_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    episode_id: Mapped[int] = mapped_column(ForeignKey("episodes.id", ondelete="CASCADE"), unique=True)
    identity: Mapped[str]
    source_url: Mapped[str | None] = mapped_column(Text)
    filename: Mapped[str]
    original: Mapped[bytes | None] = mapped_column(LargeBinary, deferred=True)
    byte_count: Mapped[int] = mapped_column(default=0)
    page_count: Mapped[int | None]
    status: Mapped[str] = mapped_column(default="queued", index=True)
    request_id: Mapped[str | None]
    lease_token: Mapped[str | None]
    lease_until: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    next_poll_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
    error: Mapped[str | None]
    raw_result: Mapped[bytes | None] = mapped_column(LargeBinary, deferred=True)


class PDFUsage(Base):
    """Reservations survive retries/deletions; no source content is retained here."""

    __tablename__ = "pdf_usage"
    id: Mapped[int] = mapped_column(primary_key=True)
    user_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    pages: Mapped[int]
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)


class PDFResultDeletion(Base):
    """Provider cleanup survives document/account deletion and worker restarts."""

    __tablename__ = "pdf_result_deletions"
    request_id: Mapped[str] = mapped_column(primary_key=True)
    next_attempt_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)


class BillingCustomer(Base):
    """Opaque store identity; multiple identities survive an account merge."""

    __tablename__ = "billing_customers"
    id: Mapped[str] = mapped_column(primary_key=True)
    user_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    product_id: Mapped[str | None]
    store: Mapped[str | None]
    period_start: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    period_end: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    access_until: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    checked_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)


class PDFPageUsage(Base):
    """One allowance debit per document, retained after document deletion."""

    __tablename__ = "pdf_page_usage"
    document_id: Mapped[str] = mapped_column(primary_key=True)
    user_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    pages: Mapped[int]
    state: Mapped[str] = mapped_column(default="reserved")
    period_start: Mapped[datetime] = mapped_column(DateTime(timezone=True))
    period_end: Mapped[datetime] = mapped_column(DateTime(timezone=True))
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
