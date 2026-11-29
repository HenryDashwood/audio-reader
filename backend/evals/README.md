# Voice command evals

A corpus of things she might say, each paired with what should happen. Run it
against a real model to find out whether a prompt change, a model change or a
settings change made the app better or worse at understanding her.

Library data, feed/directory responses and mutations use synthetic fixtures.
The conversation pipeline runs against an in-memory database; it does not change
real accounts or subscriptions. Model calls are live, and provider-hosted web
search is live when selected. Results can vary between runs.

```bash
cd backend
uv run python -m evals                               # everything
uv run python -m evals latest-of-named-show           # one request and its variants
uv run python -m evals paraphrase simulated-mishearing # the invented variations
uv run python -m evals play back-catalogue            # cases matching those words
uv run python -m evals --model deepseek/deepseek-v4-flash
uv run python -m evals --candidates 200 --repeat 3
uv run python -m evals --json runs/luna.json
```

Live runs incur provider charges, potentially across multiple model and tool calls. It exits non-zero when
anything fails or errors, so it can gate a release later.

## What a run tells you

Four verdicts, because for a listener who cannot see the screen they are four
genuinely different things:

| | |
| --- | --- |
| **pass** | it did what she asked |
| **asked** | it asked a question instead. Not right, but safe — she says one more sentence and gets there |
| **fail** | it did something else, said nothing, or answered in a language the phone's English voice cannot read out |
| **error** | the provider returned nothing usable. Kept separate so a flaky upstream is not mistaken for a bad model |

Failures print with the reason the case exists, so a red line six months from
now still explains itself.

## The world

`world.py` holds a synthetic library shaped like hers: In Our Time with a
hundred-odd episodes going back two years, two chattier podcasts, and a blog
that posts twice a week. Two more shows and a second blog exist only in the
stubbed directory, so asking for them exercises discovery.

Dates use a fixed reference day (2026-09-22 by default), with the application
clock pinned to 23:59 UTC on that same day. The world includes that day's
publications, so an unqualified weekday includes today consistently. Use
`--reference-date` to exercise another day; latest-overall expectations are
computed from that run's world. Restore cases seed dismissed, completed, and
already-restored positions separately.

The crowding is deliberate. Four subscriptions publishing six times a week
means the sixty newest items — the default `command_candidate_limit` — reach
back only about twelve weeks. Everything older used to be invisible to the
model however precisely she named it, which is what this corpus was written to
catch; `command_search_limit` now adds older episodes matching her words to
that window. Run with `--candidates` and `--search 0` to see the old behaviour.

## Adding a case

The valuable cases are the ones that come from something going wrong. Add the
case first, watch it fail, then fix it.

The [voice request corpus guide](../../docs/voice/request-corpus.md) has
examples to say aloud, including commands handled on the phone, and a template
for recording a failure. Wording-only variants share the original fixture and
expected effects in `cases.py`. Add a separate case when the expected action,
library state or preceding turns differ. Tag field failures as `regression`.

```python
Case(
    id="deep-catalogue-by-topic",
    said="Play the In Our Time episode about Athelstan",
    expect=Expect(Action.PLAY_EPISODE, episode=_guid("in_our_time", "Æthelstan")),
    why="Reported from real use: it played a different In Our Time episode …",
    tags=("play", "back-catalogue", "regression"),
    never=(_latest("astral_codex_ten"),),
)
```

- `expect` is written in terms of what the **app did** — which episode started,
  which feed got subscribed — not what the model replied. Subscriptions are
  compared against the database either side of the call, so a model that says
  "Subscribed!" without subscribing anything fails.
- Grading also rejects unrequested subscription or filing changes and verifies
  persisted completion, dismissal, and playback position. `asked` requires an
  actual needs-clarification status; a refusal or not-found result cannot pass
  as a safe question when the expected outcome was an action.
- `why` is required. It is printed with every failure.
- `never` lists outcomes that are wrong however plausible they look.
- `question_is_acceptable=False` where a question is itself the bug.
- `context` is what was already said, oldest first, when the case is the second
  half of a request. `said` is then a fragment — "the one about Agincourt" —
  which is exactly the shape a clarification comes back in, and the case is
  meaningless without the lines before it:

  ```python
  Case(
      id="follow-up-picks-from-the-named-show",
      said="the Alexander one",
      context=(_her("Play me a Rest Is History"), _app("Which episode would you like?")),
      expect=Expect(Action.PLAY_EPISODE, any_of=(...)),
      why="Her answer names the episode and the earlier line names the show …",
      question_is_acceptable=False,
  )
  ```

  Two failures are worth writing cases for, and they pull in opposite
  directions: the exchange being ignored, so her answer is read as a request
  out of nowhere; and the exchange being read too hard, so a sentence that
  stands perfectly well on its own gets dragged back to the previous subject.
- If the episode you want is not in `world.py`, add it there — and put it near
  the top of its show's list if the case needs it to be reachable.

`tests/test_evals.py` checks the harness itself — the world, the stubs and the
grader — with no model and no money. That runs in the ordinary suite.

## What is not covered

- **Transport and the sleep timer.** "Pause", "skip", "stop in twenty minutes"
  are matched on the phone so they work with no signal. They have their own
  iOS and Android tests and spoken examples in the corpus guide. The backend
  corpus checks that "play the one about sleep" is a play request.
- **Speech recognition.** Cases are the text a recogniser *finished*
  producing, and that is a real blind spot rather than a detail. A request
  that reads like a mishearing here may not be one: "play the in our stand"
  turned out to be the phone ending the turn on a transcript the recogniser
  had not committed to, halfway through her sentence. The corpus can only
  ever say what the backend did with the words it was given, and it will
  happily pass while she is being cut off mid-thought.

  So when a spoken request goes wrong, check what was actually transcribed
  before assuming the model chose badly — the timings live in
  `ios/Hearful/Speech/ListeningTimeouts.swift`. Mishearings that really are
  mishearings are still worth adding as cases.
- **Token cost.** The main runner counts model calls, not complete token or
  search costs. Use provider usage and the dedicated comparison tools to price
  a complete conversation, including retries and tool calls.
- **Feed discovery over the open web.** Library effects are limited to the
  synthetic world. A provider search can still contact the public web; the corpus
  does not establish successful real publisher discovery or capture.

## Streaming pipeline and recordings

The CLI now defaults to `--pipeline conversation`, the tool loop used by the
app. Use `--pipeline legacy` to compare the old interpreter. Compound cases
require every requested action to pass. `--audio-results path.json` substitutes
transcripts from the iOS recording benchmark into cases with matching IDs,
so the same run measures whether transcription errors changed the task outcome.
See [the voice pipeline guide](../../docs/voice/pipeline.md) for local recording
format, privacy, migration, and device verification details.

## Jev comparison (evaluation only)

`compare_jev` runs the same corpus through the production conversation executor
with three decision sources: the configured OpenAI model, a bounded Jev adapter,
and that adapter with OpenAI fallback. It does not register a production provider
or change the app's settings. Put `JEV_API_KEY` in the repository-root `.env`;
the existing OpenAI key and model settings provide the baseline.

```bash
cd backend
uv run python -m evals.compare_jev --repeat 3 --json ../build/jev-evals/comparison.json
# Small smoke test; do not mix its results into the main comparison.
uv run python -m evals.compare_jev --repeat 1 --patterns recent-by-topic compound-play-and-speed \
  --json ../build/jev-evals/smoke.json
```

The adapter sees only the application's normal conversation input, never case
IDs, expected outcomes or the synthetic world's hidden catalogue. It asks Choice
questions for request scope, action, episode, subscription, waiting newsletter
and speed in one call. Code computes weekday/latest labels from supplied dates.
The default confidence threshold is 0.9 for every decision required by an action;
it is an initial policy, not a calibrated probability of success. Speed choices
cover 0.5–3.0 in 0.05 increments. New subscriptions, compound requests, broader
library search, unmatched targets and uncertain decisions fall back. In Jev-only
mode these return a templated clarification and still receive the ordinary grade:
unsupported requests are not silently excluded or counted as successful actions.

Jobs are shuffled with a recorded seed and interleaved across configurations.
OpenAI calls are paced at 1.8-second intervals by default to avoid saturating the
account's token-per-minute limit (`--openai-interval` changes this). The benchmark
records that artificial waiting separately and subtracts it from reported command
latency. Raw command time including the throttle remains in the JSON.
Each request/repetition has its own database. A fixed reference date anchors the world
and is recorded with model IDs, prompt-source hashes, confidence, all provider
usage and per-case outcomes. JSON is saved after every completed request, with
`complete: false` until all jobs finish. Live calls cost money. Model-hosted web
search can still run; the app's feed/directory requests and mutations are mocked.
OpenAI call records contain snapshots of the exact synthetic instructions,
context and tools sent, and metadata includes prompt/tool hashes. This tracing
is evaluation-only; it does not add production transcript storage.

`command_seconds` excludes database creation/seeding but includes candidate
retrieval, model calls and execution. Model-call time is also recorded separately.
Neither includes speech recognition, phone networking or playback startup. Costs
use published standard token prices and the API's reported cached-input tokens;
web-search fees and unreported usage are listed separately rather than silently
treated as zero. Repeated synthetic prompts can get more cache hits than live
traffic, so inspect both usage and cache rates before projecting savings.

The existing corpus is a regression suite, not a representative traffic sample
or a held-out validation set. Repeats measure variability, not new independent
requests. Any threshold or prompt tuning using its outcomes requires a separate
evaluation before claiming production accuracy.

## Complete clarification conversations

The single-request corpus cannot show whether an actual question is answerable.
Run the separate conversation corpus against the same database across turns:

```bash
uv run python -m evals.conversations --repeat 3 --json ../build/jev-evals/conversations.json
```

It uses fixed user replies and actual provider-generated questions, preserving
public clarification IDs through a request serialization round trip. It checks
that no action happens before clarification, that final effects match exactly,
and that the last answer completes the request. It includes ordinals, a vague
“yes,” “neither,” cancellation, topic changes and remaining compound steps.
The saved results include processing time across all turns, model calls, token
cost estimates and spoken word count; device speech and user response time are
not measured. `--modes baseline` omits Jev. Only synthetic data is sent.

See [the voice pipeline](../../docs/voice/pipeline.md#clarification-and-follow-up-answers)
for the clarification protocol and recovery limits. Asking a question is a safe
intermediate outcome, not proof that a conversation succeeds.
