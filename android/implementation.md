# Android implementation notes

See [development setup](README.md) and [offline storage](README.md#offline-account-library).

## Sample audio and playback

- A bundled original sample recording, a mini player and full player, seek,
  pause/resume, and playback speed from 0.75× to 2× (as on iOS; spoken requests may still set 0.5–3×).
- A sleep timer beside playback speed, with the iOS choices of 5, 10, 15, 30,
  45, and 60 minutes, a rounded-up countdown, replacement, and cancellation.
  The playback service owns its monotonic deadline, so closing the player or
  backgrounding/recreating the activity does not reset it. Playback speed and
  pauses do not extend the timer. Expiry pauses audio, preserves the bookmark,
  cancels pending narration, and plays a quiet completion tone only if audio was
  playing. Timers clear when the service/process ends and are not restored after
  a restart. Ask Magpie can also set and cancel the timer.
- Media3 playback owned by a `MediaSessionService`, with system media controls,
  audio focus, unplug-to-pause, and playback independent of the activity.
- Google offline TTS rendered into short WAV chunks and assembled into **one**
  playable article. Preparation can be cancelled; missing offline voices produce
  an explicit explanation. No network TTS fallback is selected.

The sample WAV is an original Magpie introduction, generated with the Mac's
installed Alex voice. Its matching transcript is in `data/Library.kt`. It is
bundled so playback tests don't depend on a publisher's stream or a network.

## Natural voice

An optional, downloadable voice for articles: Kokoro, as text-to-speech notebooks
106 and 107 prepare it, running on the phone so it works offline. Settings →
Natural Voice downloads it, chooses a speaker for articles and removes it; spoken
replies keep the Google voice. As on iOS, `native/g2p` turns text into phonemes
(misaki in Rust), then ONNX Runtime runs the front half and LiteRT the decoder, on
the GPU where it can and otherwise on the CPU. The models, speakers and text files
arrive in `natural_voice`, an on-demand Play asset pack of about 240 MB.

The pack's files are too large for Git. `scripts/voice-pack.sh android <folder>`
copies notebook 107's `voice_folder("android")` into
`natural_voice/src/main/assets/`; builds without them leave the pack out, and
Settings says the voice isn't available yet. To try the download on an emulator,
`make android-run-bundle` installs the debug bundle in Play's local-testing mode.
A debug build also reads a folder pushed to its own files directory:

```sh
adb push android-pack /sdcard/Android/data/com.henrydashwood.magpie.dev/files/NaturalVoice
adb shell chmod -R a+rwX /sdcard/Android/data/com.henrydashwood.magpie.dev/files/NaturalVoice
```

`NaturalVoiceTest` then reads sentences end to end, logging its speed and its
memory at every decoder size, and `NaturalVoiceDownloadTest` (opt-in, with
`-e naturalVoiceDownload true`) downloads the pack; both skip when the voice is
missing. On the API 36 emulator the decoder runs on the CPU at 2.5–3× real time
once warm. With the six sizes the pack then had, the app held about 0.85 GB after its
first sentence and 1.05 GB once every size had been used. That needs XNNPACK's weight
cache (a file, so the sizes share one packed copy of the weights) and transient indirection buffers;
without them the 2 GB emulator kills it. The 8-bit decoders notebook 106 makes
would download smaller but need more memory on a CPU, so the pack keeps the 16-bit
one.

On a Pixel 10a (Android 17, pack pushed as above) the decoder runs on the GPU, and
an article reads at 2× without waiting. LiteRT prepares every size in `body.tflite`
on the GPU at once, each with its own working memory, so the pack carries three
(128, 256 and 512 frames; notebook 107's `ANDROID_SIZES`), where iOS's carries six
and loads two. The app holds about 1 GB while reading: 0.31 GB of GPU memory for the
decoder, then native heap for the phonemizer (85 MB), ONNX Runtime's `tokens`
(70 MB) and LiteRT's own copy of the decoder. Medium sentences render at 2.8× real
time or better, short ones at 1.4× or better as with six sizes; with only 192 and
512, as iOS uses, a medium sentence fell to 1.9×. LiteRT's constant tensor sharing
keeps one copy of the weights on the GPU for all sizes; without it the six-size
pack held 1.8 GB and its compiled GPU programs took 700 MB on disk rather than 50 MB.

The service starts loading the models as soon as an article is chosen, alongside
fetching its text. Each passage is one sentence (or part of a long one), and the
player asks for the next while the current one plays, so reading starts once the
first sentence is ready: on the Pixel 10a, 3.7 s after pressing play with the models
unloaded, almost all of it loading them and rendering that sentence. After five minutes paused the service frees the
voice (the app drops to about 0.35 GB); resuming plays the audio already rendered
while the models load again, so on the Pixel 10a it continued without a gap.

If the natural voice fails on a passage, or has nothing after its length in real
time plus 15 s, that passage is read with the chosen Google voice and the next
tries the natural voice again, as iOS falls back to the system voice. A hung engine
can't be interrupted, so it is abandoned and a new one loaded. With failures
injected on the Pixel, a failed passage switched at once and a hang cost about 15 s
of silence. The phone's CPU manages only 1–1.2× real time, too slow for 2× if a
phone's GPU can't run the decoder.

## Article content

The article reader displays HTML in a WebView, with headings, emphasis, lists,
links, images and captions, quotations, code blocks, tables, native MathML, and
inline YouTube/Vimeo video players. Players require a tap and an internet
connection, fit the article width, and have an **Open video in browser** fallback
for unavailable/restricted embeds or full-screen viewing. Arbitrary iframes and
publisher-specific video widgets remain unsupported.
Wide code, tables, and display equations scroll inside the article. The reader
follows the app's light/dark colors and system font scale, supports text selection,
and searches the rendered page with previous/next match controls. HTML semantics,
image alternative text, and table headers remain available to TalkBack.

`LibraryItem.html` is optional display content; `text` remains the immutable
spoken text used for narration and UTF-16 bookmarks. Plain-text items fall back
to escaped paragraphs. Like iOS, the Android reader expects the backend's existing
LaTeX-to-MathML output; it does not interpret raw LaTeX or Markdown itself. MathML
requires an up-to-date Android System WebView. No backend API or iOS contract was
changed. Signed-in article fetching uses the same endpoint and pinned saved
content ID as iOS.

A native gutter marker follows the spoken line and stays at its position while
paused. Seeking, speed changes and reopening the activity use the service's media
timeline. Scrolling by touch or accessibility, or searching the page, stops
following until **Follow reading position** in the mini player is used. The
Follow icon appears only for the currently playing article while its reader is
visible and detached; navigating elsewhere removes that action.
Automatic scrolling is suppressed during touch exploration. The marker is
purely visual and does not interrupt TalkBack announcements or text selection.

The renderer records the voice's `onRangeStart` sample frames while synthesizing
and maps them into the joined WAV's timeline. Engines without word-range callbacks
use the current sentence's start (bounded chunks for unusually long sentences);
no word timings are estimated. The display aligns
spoken UTF-16 ranges with common word runs in the HTML, skipping URLs and MathML,
matching the iOS approach. Unmatched content may have no exact visual position.

HTML is sanitized with jsoup. Article scripts are stripped and blocked by CSP;
only bundled app-owned geometry code is explicitly evaluated. No JavaScript-to-
native interface is exposed. Forms and local file/content access are disabled.
Only canonical YouTube/Vimeo embed URLs survive sanitization and CSP; player
scripts execute in sandboxed remote frames. Players receive the app origin as
the referrer; ordinary article images still suppress referrers. Web links open externally; remote images use
HTTPS without referrers or third-party cookies. Image bytes aren't explicitly
cached for offline use yet. The bundled **Field notes → Reading beyond plain text**
sample includes an offline image, quotes, code, inline/display equations, and a
table. `ArticleReaderTest` checks rendering, page overflow, find, 200% text, dark
mode, marker alignment/following, and activity recreation; physical TalkBack/math speech acceptance is pending.

## Design reference

The SwiftUI screens under `ios/Hearful/Views/` are the product design reference.
Match their information hierarchy, screen names, and content; use native Material
components and Android navigation conventions. Following and episode screens use
plain lists; search opens from the toolbar; the reader uses system typography and
toolbar actions. Do not add marketing headings, subtitles, sample badges, or a
separate command-testing interface to those screens. Keep the sample disclosure
in Settings. Article and episode rows have only a play button, with no overflow
button. Match iOS filing gestures: swipe toward the end to dismiss in Latest and
Saved, and toward the start to mark read/played or restore an item. Publication
rows do not offer the leading dismissal swipe. Long-press menus and TalkBack
custom actions expose filing and article saving without requiring swipes.
Feed headers have a management menu beside the title, matching iOS. Signed-in
Manage sources lists primary and additional sources, their host or newsletter
type, and any update failures. It combines other followed publications (including
all their sources) and separates non-primary sources. The backend owns duplicate
article selection and shared progress. Unsubscribe removes the whole publication
from Following while preserving Saved, bookmarks, and active playback. As on iOS it
is in the show's menu (with progress on the menu button), not in Manage sources, which
closes with Done; subscribed previews also offer Unsubscribe. Forwarded newsletters explain how to stop their
forwarding rule. Source addresses display only their host, never private URL tokens.
Signed-out samples retain the account-required explanation and fixed catalogue.
Add sources searches podcasts and library episodes, discovers feeds from websites,
and previews content before subscribing.
As on iOS, Settings' Account section holds Sign-in Methods (one section per provider,
marked Connected or offering Continue), Sign Out, and Delete Account with confirmation.
Home screen and Quick Settings actions are available alongside assistant library browsing
and newsletter management. Settings offers "Turn Off AI Data Sharing" (with confirmation)
or "Review AI Data Sharing", as on iOS. Without permission, the voice sheet says what still
works and offers "Enable other voice requests"; a request needing AI is explained aloud
rather than interrupted by a prompt. Requests handed over from outside still offer consent.

## Settings parity

Playback speeds apply independently to podcasts and narrated articles; changing
an inactive content type never changes current playback. Existing shared-speed
preferences migrate lazily to both types. Changes from system media controls are
saved to the active content type as well. Spoken replies and newsletter addresses
use the article speed, read again for each reply.

The voice picker and renderer share one policy: only installed, offline Google
voices are offered. The automatic choice prefers an English UK voice. Explicit
selection is persisted by engine voice ID; a missing selected voice prompts a new
choice rather than silently changing it. Selection takes effect on the next
article start, including regeneration of cached narration from its text bookmark.
Voice previews use transient audio focus and stop when Settings leaves the
foreground. Voice downloads return to a refreshed catalogue.

Conversation settings persist Keep listening after replies and a 10, 15, 20, or
30-second follow-up wait. With TalkBack, each turn requires an explicit double tap
on the microphone so spoken announcements cannot enter an automatically opened microphone.
Assistant browsing and automation depend on compatible Android system services,
as described below. Siri itself is iOS-only. Privacy/support links use the same destinations
as the Swift client.

## Newsletters

Settings shows the signed-in account's newsletter address, with copy/share actions
and offline read-aloud or letter-by-letter spelling. Speaking pauses the shared
player and resumes it only after speech ends; independent playback controls or an
account change cancel speech without restarting audio. Leaving Settings stops the
readout. Address speech never starts the microphone or requires AI permission.

Pending senders appear at the top of Latest, as on iOS. Follow adds their messages to the
library; Block asks for confirmation before deleting their messages and dropping
future emails. Requests are serialized and scoped to the current account session.
Late refreshes cannot restore an approved sender, and failed writes keep the row
available for retry. Account changes clear the address, sender list and signup
result; old rows cannot act on the next account.

When website feed discovery fails, Sign up by email explicitly asks the site to
send its newsletter to the Magpie address. The result distinguishes a submitted
request from a signup that needs finishing by hand, with address copy/share for
the latter. Signup uses the existing backend's sixty-second allowance and needs
no AI consent. No website signup is submitted just by searching for feeds.

## Account and platform boundaries

Signed-in accounts load real feeds, latest episodes, saved articles, and saved
podcast positions using the existing API. Podcast playback streams the real
HTTPS audio URL and reports position on pause and every thirty seconds. Finished
status uses the existing played-state endpoint for both articles and podcasts.
The service stops and clears account playback when the session changes.

The sample repository and sample capture inboxes remain separate while signed out.
There is no automatic upload of sample content, preview progress, or sample URLs.
Account metadata/text now has a private durable cache, and guarded podcast
positions have an account-scoped retry journal. Shared article bookmarks work in
both native players, and structured assistant requests have durable recovery.
New saved links and confirmed shared content have their own durable queue. A
previously identified session can queue captures after an offline restart; a new
session must identify its account first. Podcast audio supports manual and
automatic downloads; see [podcast downloads](../docs/podcast-downloads.md#android).
AppFunctions are implemented and tested through the Android platform; full Gemini
acceptance needs Google preview access. See the [acceptance matrix](../docs/android-acceptance.md). Backups and device transfers of preview preferences are disabled.

## Home screen shortcuts and Quick Settings

After opening Magpie, hold its app icon for Ask Magpie, Continue listening, Play
latest, and Saved articles. Settings → Home screen and Quick Settings can pin
these actions or a particular library item/show. Reading pins open the reader;
listening pins resolve and play that item; show pins choose the latest unfinished,
undismissed item. The launcher asks for confirmation before pinning when supported.
Targeted shortcuts contain only scoped identifiers, never credentials or article
text. They require the account that created them and cannot silently switch to
another account or the sample library. Account lookups use the existing episode
endpoint and do not replace the search currently displayed in Magpie.

Continue listening preserves the loaded player's current clock, or resolves the
last item stored under the current account. Closing the mini player preserves this
explicit continuation choice; completion clears it. Podcast media positions and
article text bookmarks remain separate. A pending shortcut has a bounded wait and
Cancel control. Changed accounts, explicit media controls, sleep expiry, and audio
disconnection prevent a late response from starting playback. Recreating an
activity does not replay its original shortcut intent.

Ask Magpie and Continue listening also have Quick Settings tiles. Android 13+
can show the native Add tile prompt from Settings; Android 12 users can add them
with Quick Settings → Edit. Tiles request device unlock before opening the app.
The Ask launcher shortcut, home-screen pin, and tile start listening once Magpie
is in the foreground and unlocked. Android microphone permission is still required;
denial offers Open settings. TalkBack keeps an explicit tap on the microphone.
An installation-specific random proof, stored privately and excluded from backup,
is published only to the Android shortcut host and permission-protected tile.
Ordinary exported intents cannot authorize recording, even if they request it.
The launch is consumed once; backgrounding, recreation, closing, starting another
request, and account changes invalidate pending permission replies. Returning to
the app never reopens the microphone automatically. Missing offline recognition
still produces the existing capability explanation without a network fallback.
Android 14+ uses the PendingIntent tile launch API; Android 12–13 use the guarded
legacy overload because the replacement is unavailable there.

Trusted Android media clients can browse Latest, Saved, and followed shows, search
the account library, and prepare or play an item through Magpie's playback service.
Both Media3 browsers and legacy platform browsers are supported. Browsing exposes
metadata and scoped IDs, without loading article text or exposing playback URIs.
Search does not replace the search displayed in Magpie. Folder IDs are invalidated
when accounts change; unrelated apps without Android media access are rejected.

Preparation resolves the account item and its bookmark, and renders article audio
on device when necessary. It stays paused until the client sends Play. Search can
select a named episode or the latest unfinished item from a followed show; an empty
playback search selects Latest. Controls from another media client, cancellation,
account changes, sleep expiry, and audio disconnection invalidate pending preparations.
Cancelled or failed preparation also suppresses the requester's queued Play,
preserving the previous item's paused position until a fresh explicit Play.
Podcast clocks and article text bookmarks remain separate. Arbitrary URIs and
multi-item queues are unsupported.

On Android 16 devices with a compatible AppFunctions metadata indexer, Magpie
also publishes structured AppFunctions for
listing followed shows, finding library items, and checking listening status.
Discovery follows account sign-in state; every invocation also checks the account
independently. Searches support show, unheard, duration, and result-count filters
against up to 100 candidates. Unknown durations are excluded only when a duration
ceiling is requested. Results contain scoped IDs and metadata, without article
text, credentials, or playback URLs. Account changes discard pending results;
caller cancellation stops the pending lookup. Status reads the existing service
player without starting playback. Devices below API 36 keep the service disabled.
Platform integration is verified on the API 36.1 emulator. The original API 36
image does not register the current schema; these actions are unavailable there.
Run `AppFunctionsTest` on an API 36.1 or newer emulator; it explicitly skips older
images. This is separate from the app's Android 12 minimum. The KSP compiler
generates the permission-protected service and schema from the
annotated Kotlin functions; generated files are not committed.

Structured playback actions can pause, skip, seek, set/undo speed, set/cancel a
sleep timer, play an item, continue listening, and play Latest or a followed show.
They use the same playback service and confirm its actual state. Play waits for
both active audio and foreground-service ownership; Android background-start
denial returns a one-use action to open Magpie for the selected, account-scoped
item. A pending start is cancelled by caller disconnection, account changes, or
independent controls. Stale item/show IDs are rejected before interrupting audio.
Local controls do not wait for unrelated library refreshes. Speed undo expires
after ten minutes and preserves later changes. Sleep durations round up to whole
minutes; podcast and article speed preferences stay separate. Rendered article
positions use guarded shared text bookmarks when supported, with local bookmarks for older servers.

Structured filing marks an explicit or current item played/read, dismissed, or
restored through the existing account action API. Library Undo reverses the last
reversible filing or subscription action; speed Undo remains a separate local
action. These typed requests do not use AI or require AI consent. The shared
account coordinator rejects overlapping changes, retains original request IDs
after uncertain failures, and keeps confirmed receipts until local reconciliation
finishes. Retrying a current-item request retains its original target even if
playback has changed. Pending requests and receipts clear on account changes.
After checking a stopped or unconfirmed request, a caller can explicitly request
a new change; normal retries never silently repeat a potentially completed action.
The player drains older podcast progress before a server mutation, applies filing
and restored text bookmarks through the same voice playback coordination, and
leaves uncertain results paused. Independent controls and caller cancellation
cancel the original request without resuming old audio. Network cancellation
closes the connection; no account credentials follow redirects.
An uncertain podcast clock also stays off the server when the user switches to
another item, until the corresponding result or a new item state is confirmed.
Request recovery and guarded podcast progress persist across restart. Recovered
receipts reconcile their matching filing guards without replaying historical audio
or overwriting a later listening choice.

Assistant navigation can open Latest, Following, Saved, Now Playing, Shortcuts,
an item, or a followed show. Returned actions are immutable and one-use; the user
opens them to navigate without starting audio or microphone capture. Generic
screens remain available before sign-in. Account-bound actions are checked again
when opened and when the screen consumes the route. Removed shows are rejected,
and opening an item or show preserves ongoing playback.

Free-form assistant requests use the same account conversation as Ask Magpie.
Whole playback, speed, sleep, and speed-Undo commands run on device, including
before sign-in. Library Undo uses the typed action API without AI consent. Other
library requests require sign-in and the account's existing AI permission. The
adapter returns questions for the assistant to ask, and subsequent answers share
conversation history with the app. It confirms actual service playback before
announcing a start; Android background-start denial returns an action to open the
selected item instead.

Missing permission, a twenty-second request deadline, or an unconfirmed result
returns a one-use action to continue the original text in Ask Magpie without
starting the microphone. The intent contains an opaque capability, with the text
stored privately in memory for up to ten minutes. Recovery retains the original
request ID and confirmed receipt; checking a confirmed result does not repeat the
server mutation. Concurrent library requests cannot take over each other's conversation. Explicit
player controls remain available to interrupt a pending request. Caller cancellation, account changes, and independent player
controls stop pending work using its original account and leave uncertain audio
paused. Speed Undo is shared across the app and assistant, expires after ten
minutes, and preserves later manual changes. Free-form requests and their receipts
now survive process death; the one-use navigation handoffs remain in memory. After
a restart, open Ask Magpie to review unfinished requests. Structured filing/Undo
requests use the same journal and recovery controls, preserving their original
route, item and request ID. They can be checked or dismissed without AI consent.
An interrupted current-item action retains its original item when playback changes;
starting a new change keeps the older request available for review.

`followPublicationUrl` discovers website/feed addresses without AI. A single feed
is followed directly; multiple feeds return named choices without subscribing.
The assistant asks the user to choose and passes the unchanged choice ID with the
original website. Choices are checked against fresh discovery and bound to the
account and session. Results contain the canonical, account-scoped followed show;
already-followed feeds and retries after a lost reply are recognised without
creating another subscription. `getNewsletterAddress` returns the current signed-in
account's address without AI permission; it does not send a signup request.

Google describes AppFunctions/Gemini integration as an
experimental private preview; launcher/tile availability does not establish
Gemini support or phone acceptance.

## Ask Magpie

Ask Magpie matches the iOS voice sheet: a half-height sheet whose large microphone
area is one control, with a status caption and the conversation beneath it. The
in-app microphone buttons open it straight into listening; tapping again finishes
speaking or interrupts. There is no typed input. TalkBack users start each turn
with a double tap, untrusted shortcuts never start the microphone, and unfinished
requests are reviewed separately. Speech-model, permission and recovery
controls appear only when relevant.

As on iOS, each moment has a cue: a tick when the sheet opens, a tone and click when
a request starts, a distinct tone with a strong vibration once the microphone is live,
a tone when speech is captured, a tone if a reply takes over 8 seconds, a tone when a
follow-up ends quietly, and an error vibration. Failures are spoken as well as shown.
Clarifying questions allow at most three follow-ups; answering one by tap keeps the
conversation going. Pause, resume and skip end the exchange but leave the sheet open.

Opening asks for microphone permission and uses Android's on-device recognition
service, with an English (United Kingdom) model. Capability checks distinguish
missing, downloadable, and pending models; downloads require an explicit action.
There is no network recognition fallback. Recognition, spoken replies, and article
narration remain on device. Audio recordings are not retained.

Local playback, speed, undo-speed, sleep-timer, and end-conversation commands work
without an account or AI permission. Free-form library requests use the existing account
AI consent and command-stream contracts; explicit library Undo uses the typed
action route without AI. Partials are captions; only final
recognition text becomes a command. Live conversation history stays in memory and
clears across accounts. Unfinished free-form requests retain their original text,
ID, target, recent context and any confirmed receipt in private storage excluded
from backup. They are saved before dispatch and before local reconciliation.

"Check saved requests" (offered when a change could not be confirmed) lists each unfinished request, including after a restart; the microphone sheet itself does not, as on iOS. Saying "did that work?" checks the last one. Check this request uses
the original ID/body; an already-saved receipt needs no repeated command. Recovery
refreshes current library state rather than applying an old filing receipt over
newer changes, and reports historical playback results without restarting audio or
changing speed. A confirmed Dismiss request cancels unfinished server work, refreshes
the library, releases its progress guard, and removes that recovery record; it does
not undo completed changes. Cancellation, storage or connection failures retain
the record. Dismissal works without AI consent. Signing out clears the account's
journal. Loading recovery does not start the microphone or send a command.

The playback service pauses audio for a conversation and owns its resume decision.
Spoken replies finish before new playback or follow-up capture. Closing or
backgrounding the screen stops speech and recognition. Account changes, explicit
media controls, sleep expiry, and a disconnected audio route invalidate the old
resume decision. An uncertain remote result leaves playback paused until the
user checks the original request or explicitly resumes. Server filing receipts
never resend mutations or report an old
clock over a newly completed episode. The final compound playback choice starts
only after the other confirmed effects have been applied.

Article narration prepares the resume passage first, then synthesizes passages
as Media3 needs them. Long articles no longer have the 30,000-character guard.
The whole article remains one media item, including for assistant and system
controls. Its duration initially includes estimates for unprepared passages;
measured audio durations replace those estimates without changing text bookmarks.
The private disposable cache keeps at most six completed passages unless a file
is still being read, plus the passage currently being prepared. Seeking can
regenerate an evicted passage. Cancellation, replacement and account changes
close the voice and discard its temporary audio. A later synthesis failure stops
playback without marking the article finished. Each passage has a voice timeout.
Measure audible transitions, startup latency and battery on the Pixel separately.

Article bookmarks contain the immutable content version and a **UTF-16 offset**
into the exact input text. For now, resume repeats the start of the current chunk.
The visual reading marker uses word timings when the voice supplies them; durable
resume remains at the chunk boundary. Podcast bookmarks use actual media milliseconds. Article positions are **never** written
to the backend's existing `position_seconds` field. Shared article progress uses
the guarded text-bookmark contract documented in `docs/progress-sync.md`.

Opening the app restores the remembered account or sample item paused. Podcasts
resolve current account metadata and position; articles show their title without
fetching text or starting the speech engine until explicit Play. Dismissing the
player disables automatic restoration while preserving explicit Continue listening.
Completed/unavailable items and previous accounts cannot reappear.

Media3 playback resumption and the media-button receiver let system Play resolve
the remembered item when the service is recreated. Metadata-only system queries
use the current cache without fetching text or preparing audio. New playback,
Pause, account changes and caller cancellation invalidate pending work. Emulator
service-recreation coverage is separate from physical-device process-death,
lock-screen and Bluetooth acceptance; see the [acceptance matrix](../docs/android-acceptance.md).

## Filing and discovery

Item menus on Latest, publication lists and search results offer
read/unread or played/unplayed, individual dismissal, and restoration to Latest.
Rows use long-press menus and TalkBack actions alongside the iOS filing swipes.
As on iOS, the reader has no filing menu.
Signed-in changes use the same durable typed requests as assistant actions,
without AI consent. A lost reply can be retried or checked in Ask Magpie after
reopening the app. Filing the active item stops its old progress; marking it
unread/unplayed resets its bookmark, while Undo retains the previous bookmark.
Sample changes stay local and are saved before being acknowledged.

Latest groups unfinished listening items under Continue listening without
duplicating rows. Library rows show live playback state, podcast time remaining,
text-based article progress and finished status. Publication dates appear in lists
and the reader; publisher artwork appears in lists, publication headers, both
players and system media metadata. Optional metadata survives account caches and
request recovery, with placeholders for missing or unavailable images.

The [acceptance matrix](../docs/android-acceptance.md) tracks the remaining
physical microphone, confirmation, TalkBack, Bluetooth and long-session audio
checks separately from emulator verification.
Keep AppFunctions an optional adapter over the same action layer.

Following has a leading Add sources action. While signed in, typing searches the
podcast directory and account episodes; pasting a website or feed address offers
feed discovery. Multiple feeds require a choice, and a single feed opens its
preview. Preview episodes can be read or played before subscribing. Subscribe
updates Following only after server confirmation. Searching the web for a
publication is a separate, explicit AI action with account consent, offered (as on
iOS) only when nothing else matched. Results arrive as you type, in the iOS order
(library, its episodes, the podcast directory, the web), filtered by All, Sources or
Episodes; a pasted address shows an "Open podcast or feed" row. Settings provides
review and withdrawal of that permission. Failed directory lookups keep
successful library matches available. Old queries, closed screens, and changed
accounts cannot restore stale discovery results. While signed out, addresses
stay in a separate local inbox and never become simulated subscriptions.

## Incoming sharing and browser capture

`ShareActivity` accepts `ACTION_SEND` with `text/plain` or `text/html`. It reads
`EXTRA_TEXT` (or a single plain-text/web-URI ClipData item), optional
`EXTRA_SUBJECT`/`EXTRA_TITLE`, and `EXTRA_HTML_TEXT`. It requires one unambiguous
HTTP(S) URL without credentials. Multiple links, arbitrary content/file URIs,
unsupported types, and payloads over 2 MB UTF-8 are rejected with an explanation.
Shared HTML is previewed as plain text; it never executes in the share screen.

The share screen is a Material bottom sheet over the sending app (a translucent
activity, light and dark). Every state has the same structure: the Magpie mark and
a heading, a card naming the item and its site, one status line, then the actions.
A shared link to a PDF (a `.pdf` path, or one the account API recognises as a
PDF) skips page capture. The sheet names the file and its site, notes that
Datalab prepares the text privately, and offers only **Save** and **Cancel**.
A share Magpie cannot use at all shows why, with only **Close**.

For other HTTPS pages, the share screen always offers **Sign in or capture page**,
including pages that appear readable but contain only a preview. A detected
Ghost membership gate instead offers **Sign in to website** and does not queue
its preview, even if Save was tapped while the page was loading. After signing
in inside Magpie, Preview article must capture an unlocked page before saving.

Capture page is an explicit HTTPS browser action. It does not access the sending
browser's tab or cookies. The user can authenticate to a publisher in Magpie's
WebView, then choose Preview article. Automatic capture requires two matching
snapshots across separate settling intervals. A changing page, blocked request,
identity mismatch, ambiguous article, or detected membership gate returns a
review outcome rather than silently completing a pending Save. **Save link only**
is an explicit fallback. Manual capture remains available even when extraction
returned text, because an unrecognized publisher may supply a preview.

`scripts/capture_policy.js` owns platform recognition, canonical identity rules,
access evidence, and bounded layout adapter selection for both browser engines.
No publication allowlist is used to repair redirects. A main-frame GET is retried
only after an HTTP 400 response explicitly identifies the exact repeated
`open=false` query parameter; unrelated parameters remain byte-for-byte intact.
Substack identity flags are ignored only on a recognized Substack page, including
custom domains with its application bundle. Other query values, article paths,
and origins must still match. See [capture reliability](../docs/capture-reliability.md)
for policy boundaries, reproducible coverage, live results, and limitations.

Visible capture permits one user-initiated popup with its own displayed address.
The parent page stays alive for the website's normal `postMessage`/close return;
**Close window** returns to it without capturing the sign-in page. Nested and
unsolicited popups are rejected, and hidden capture never opens a new window.
This does not make every identity provider compatible with WebView. In particular,
[Google does not support embedded-browser sign-in](https://developers.google.com/identity/gsi/web/guides/supported-browsers).
Use the publisher's email sign-in where available. Opening Chrome separately does
not transfer its website session into Magpie's capture browser.

The WebView has no native bridge, app authorization headers, file/content access,
third-party cookies, mixed content, downloads, or website permission grants.
Certificate errors are rejected. Website cookies/storage remain in Magpie's
WebView profile, separate from Chrome; physical publisher-login acceptance is
still required. A browser preview survives ordinary Compose updates; activity
recreation reloads its original URL. Process death returns an unconfirmed capture
to the original share for fresh review instead of restoring HTML in a Bundle.

Confirmation queues the original URL, title, HTML, content format, timestamp,
and replacement intent under the current server/account owner. A changed account
requires review again. Captures use the existing `/saved/replace` contract,
including the iOS warning that changed text resets listening. Each confirmed
capture keeps its own queue ID and upload order. This preserves an earlier offline
HTML copy if a later link-only capture fails, and an older in-flight acknowledgement
cannot remove the new content. Earlier URL-only
attempts for the same address are superseded by a later confirmed text capture
only after that text uploads successfully, so a failed URL fetch cannot block
its signed-in replacement. Legacy URL-only
queue rows remain readable. Opening Magpie navigates to Saved and starts normal
foreground preparation; resuming an already-open app also checks its queue; closing the share leaves accepted content on disk.

`IncomingSharingTest` covers confirmation, cancellation, repeated intent delivery,
activity recreation, disk persistence, offline failure/retry, account changes,
queue replacement races, real WebView extraction, invalid content identity,
and 200% text/dark appearance. These use isolated accounts and page fixtures.

## Reliability diagnostics

Settings → Privacy & Support → Share app diagnostics controls voice-attempt and
crash/freeze summaries. It defaults to enabled; turning it off immediately stops
new reports and clears pending diagnostics without affecting the library or
playback. Signed-out sample sessions never report.

Spoken requests record coarse outcomes, capture/response timing, local transport
or sleep actions, and whether TalkBack was active. The request and its summary
share a trace ID when a backend command was sent. No transcript, audio, article
content, exception message or raw stack enters a diagnostic payload. Android
recognition does not expose an initial audio-buffer time, so that field is omitted.

Reports use the existing authenticated `/events/voice` and `/events/diagnostic`
contracts. A private queue outside Android backups retains at most 50 reports per
account for 30 days, retries after connectivity returns, and clears on sign-out
or opt-out. Session checks prevent delayed requests from using a different
account's credentials. Recent acknowledgements prevent a recovered crash from
being queued twice after a restart.

Android system process-exit records supply Java/native crash and fatal ANR
summaries on the next launch. A random process marker connects them to a private
account/session record; the OS never receives the account ID or token. Only a
matching account and credential can submit the previous exit. A separate check
records foreground main-thread freezes lasting at least five seconds, after the
thread responds again; background, screen-off and debugger sessions are excluded.
These are best-effort summaries: they do not collect stack traces or replace
physical-device performance and crash acceptance.
