# Backend operations

## Telemetry

Traces, logs and metrics go to [Logfire](https://logfire-eu.pydantic.dev)
(the EU instance — a token issued for one region is rejected by the other).
`src/audioreader/telemetry.py` sets it up; FastAPI and httpx are
instrumented, and the existing `logging` calls are forwarded rather than
rewritten, so they still reach stdout and Railway's log view as well.

- `LOGFIRE_TOKEN` — the write token for the `hearful` project, set as a Railway
  service variable and read from `.env` locally. `LOGFIRE_API_KEY` is accepted
  as well, since that is what this project's `.env` has always called it.
  **With no token nothing is sent**, which is what makes tests and local
  development need no configuration at all. Never commit it.
- `AUDIOREADER_ENVIRONMENT` — the label telemetry is filed under. Railway's own
  `RAILWAY_ENVIRONMENT_NAME` is read as a fallback, so a deploy says
  `production` on its own; locally it stays `development`.
- `AUDIOREADER_TELEMETRY_SQLALCHEMY` enables database connection and query
  spans (default false). Enable temporarily when investigating database
  performance and restart the service after changing it. Background workers
  generate these spans even when idle.
- `AUDIOREADER_TELEMETRY_TRANSCRIPTS` — whether her spoken words are attached
  to the telemetry for a command (default true, see below).

The token in `.env` is enough to send from a laptop. To use the CLI as well —
`logfire projects`, and sending from a checkout with no `.env`:

```bash
uv run logfire --base-url='https://logfire-eu.pydantic.dev' auth
uv run logfire --base-url='https://logfire-eu.pydantic.dev' projects use --org 'henry-dashwood' 'hearful'
```

**One wide event per command.** A spoken request emits a single `command` span
carrying everything the pipeline learned, rather than a trail of log lines to
be reassembled later. The reason is that every question worth asking spans the
whole request — *which commands were misunderstood, and what did her library
look like when they were?* — and that is one row to group by, not a search
through many. The line-per-step alternative optimises for writing; this
optimises for asking.

It exists because the HTTP status code answers none of it: a request that plays
the wrong episode is a perfectly successful 200.

| | |
| --- | --- |
| `action` | what she got |
| `model_action` | what the model asked for — the gap between the two is how often we overrode it |
| `failure` | `none`, or how it went nowhere: `invalid_decision`, `episode_not_offered`, `show_not_found`, `invalid_episode_pick`, `episode_not_in_show` |
| `transcript`, `transcript_words` | what she said, and how much of it arrived |
| `conversation_turns`, `expects_reply` | how far into an exchange this was, and whether we asked her something — together, whether clarifying gets anywhere |
| `candidate_count`, `feed_count` | the size and breadth of the haystack |
| `search_query` | the show name the model heard |
| `episode_id`, `episode_title`, `feed_title`, `episode_age_days` | what she was given, and how far back it was reached for |
| `speed` | the multiplier, for `set_speed` |
| `llm_calls`, `llm_input_tokens`, `llm_output_tokens`, `llm_seconds` | what it cost, summed over a request — naming a show asks the model twice |
| `telemetry_id`, `provider`, `model` | which pseudonymous diagnostic stream, and against what |

Deliberately absent: `failure` and `action` are seeded with plain strings
(`none`, `error`) rather than left null, so a group-by buckets successes and
outages alongside every way of failing instead of dropping them.

Some queries this is shaped for:

```sql
-- where commands go wrong, and how often
select action, failure, count(*) from records
where span_name = 'command' group by action, failure order by count(*) desc

-- cost of a spoken command, from real token usage rather than the rate card
select model, avg(attributes->>'llm_input_tokens'), avg(attributes->>'llm_seconds')
from records where span_name = 'command' group by model

-- is the phone truncating her? short transcripts, grouped by outcome
select attributes->>'transcript_words' as words, action, count(*) from records
where span_name = 'command' group by words, action order by words

-- does asking her a question lead anywhere? a clarification she answers
-- arrives as a second row with conversation_turns > 0
select attributes->>'conversation_turns' as turns, action, count(*) from records
where span_name = 'command' group by turns, action order by turns
```

None of that is a correctness label; nothing in a request knows whether it was
right. It is the set of proxies that can be measured without one. Anything it
surfaces belongs in `backend/evals` as a case, which is where a number that
means something comes from.

**No sampling, deliberately.** The usual advice with wide events is to keep
errors and slow requests and sample the healthy remainder at a few percent.
That arithmetic assumes volume this app does not have: twenty commands a day is
not a sampling problem, and throwing away nineteen in twenty successes would
leave the "what does normal look like" baseline too thin to compare a bad week
against. Revisit it if this ever serves more than a handful of people.

**Transcripts are sent, and the privacy policy says so.** Without them a wrong
answer cannot be diagnosed: everything else on the span says what happened and
nothing says what was asked for. The policy's "Keeping the app working" section
discloses this, names Pydantic Logfire, and promises deletion after 30 days.
**That 30 days is Logfire's Personal/Team retention** — moving to a plan with a
longer window makes the policy untrue, so change the policy at the same time.
The same goes for turning `AUDIOREADER_TELEMETRY_TRANSCRIPTS` off.

Two things are kept out deliberately, and both are guarded by
`tests/test_telemetry.py` because both would return silently. The FastAPI
instrumentation is given an explicit attribute mapper: its default uploads
every parsed endpoint argument, which for `POST /command` is the transcript
*and* the `User` row with her email address in it, whatever the setting above
says. And the caller's IP address, which the ASGI instrumentation records on
every request span, is scrubbed — it answers no question this telemetry exists
to answer, and the policy says it never leaves the server.

## Backups

Two layers, protecting against different things.

**Railway point-in-time recovery** is enabled on the Postgres service. It covers
mistakes — a bad migration, rows deleted by accident — and restores to any
moment. It does not cover losing the project or the account, because it lives
inside them.

**`backend/scripts/backup-db.sh`** covers that second case by putting a dump
somewhere Railway does not control:

```bash
DATABASE_URL='<Railway public connection string>' backend/scripts/backup-db.sh
```

Use the **public** connection string from the Postgres service's Connect tab —
the one in the service variables points at `postgres.railway.internal`, which
only resolves inside Railway. Dumps land in `~/HearfulBackups` (override with
`HEARFUL_BACKUP_DIR`), are `chmod 600`, and anything older than 30 days is
deleted.

That retention is a privacy decision as much as a housekeeping one: the privacy
policy promises deletion is permanent, and a backup kept indefinitely would
quietly make that untrue. If you change `HEARFUL_BACKUP_RETENTION_DAYS`, change
the policy to match.

The dump contains every user's email address, listening history and encrypted
Apple tokens. The script refuses to write anywhere inside this repository, which
is public.

To restore one:

```bash
pg_restore --no-owner --no-privileges -d '<target database url>' hearful-<stamp>.dump
```
