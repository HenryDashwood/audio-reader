# Configuration

Use environment variables or `backend/.env`. Local database defaults match
Docker Compose. [Settings](../backend/src/audioreader/config.py) defines the
defaults and validation rules. The table omits the `AUDIOREADER_` prefix.

| Setting | Purpose |
| --- | --- |
| `DATABASE_URL` | PostgreSQL connection |
| `POLL_INTERVAL_SECONDS` | Set to 0 for external scheduling with `python -m audioreader.feeds.poller` |
| `FEED_FAILURE_THRESHOLD`, `ORPHAN_FEED_RETENTION_DAYS` | Broken feed reporting and pruning |
| `COMMAND_CANDIDATE_LIMIT`, `COMMAND_SEARCH_LIMIT` | Recent episodes and older search matches sent to the model |
| `COMMAND_RATE_LIMIT_PER_MINUTE`, `COMMAND_RATE_LIMIT_PER_DAY` | Per-account voice limits per process. Multiple replicas multiply the effective limit |
| `LIBRARY_ACTION_RATE_LIMIT_PER_MINUTE` | Separate allowance for direct actions and offline replay |
| `SESSION_IDLE_TIMEOUT_DAYS` | Token lifetime after last use. Set to 0 to disable expiry |
| `DEVELOPMENT_AUTH_TOKEN` | Fixed local account. Only valid with `ENVIRONMENT=development` |
| `INBOUND_EMAIL_DOMAIN`, `INBOUND_EMAIL_SECRET` | Domain and Worker HMAC secret. Leave blank to disable [newsletters](newsletters.md) |
| `INBOUND_EMAIL_MAX_BYTES`, `INBOUND_RAW_RETENTION_DAYS` | Message size limit and raw mail retention. Articles survive raw mail expiry |
| `NEWSLETTER_PENDING_RETENTION_DAYS`, `NEWSLETTER_SIGNUP_WINDOW_DAYS` | Pending sender lifetime and signup matching period |

`GET /health` checks liveness without touching PostgreSQL, so a database outage
does not trigger a restart loop. Keep the public App Store links `/privacy`
and `/support` available without authentication.

See [sign-in and linked accounts](sign-in.md) for Apple and Google configuration,
migration and device checks.

## Revoking Sign in with Apple on account deletion

App Store guideline 5.1.1(v) asks that deleting an account also revokes the
Apple grant. That needs a Sign in with Apple key from the developer portal
(Certificates, Identifiers & Profiles → Keys → enable Sign in with Apple,
configured for the app's App ID). The `.p8` downloads exactly once.

- `AUDIOREADER_APPLE_TEAM_ID` — 10 characters, from Membership details
- `AUDIOREADER_APPLE_KEY_ID` — 10 characters, shown on the key's page
- `AUDIOREADER_APPLE_PRIVATE_KEY` — the `.p8` file's contents. Real newlines
  or `\n` escapes both work.
- `AUDIOREADER_APPLE_TOKEN_ENCRYPTION_KEY` — a Fernet key encrypting the
  stored refresh tokens. Generate one with:

  ```bash
  python -c "from cryptography.fernet import Fernet; print(Fernet.generate_key().decode())"
  ```

Leave any of the first three blank and revocation is skipped entirely —
deletion still works, it just goes unreported. That is deliberate: erasing her
data must never depend on Apple being reachable, and the same is true if the
encryption key is lost or rotated. The worst case is always an un-revoked
grant, never an account that outlives the request to delete it.

The chain is: the app sends Apple's single-use `authorization_code` at
sign-in → the backend trades it for a refresh token and stores it encrypted on
`user_identities` → `DELETE /me` revokes with that token before deleting the
row. Accounts created before this existed have no token and simply skip the
revocation step until their next sign-in.

## Choosing an LLM provider

The test suite stubs the LLM, so no API key is needed to run it.

`AUDIOREADER_LLM_PROVIDER` selects the backend; the bare vendor key names
(`OPENAI_API_KEY`, `ANTHROPIC_API_KEY`, `OPENROUTER_API_KEY`) are read as-is from `.env`.

| Provider | Key | Model setting |
| --- | --- | --- |
| `openai` (default) | `OPENAI_API_KEY` | `AUDIOREADER_OPENAI_MODEL` |
| `openrouter` | `OPENROUTER_API_KEY` | `AUDIOREADER_OPENROUTER_MODEL` |
| `anthropic` | `ANTHROPIC_API_KEY` | `AUDIOREADER_LLM_MODEL` |

The default is direct OpenAI Responses with `gpt-6-luna` and reasoning `none`
for voice understanding, streamed conversations, and publication discovery.
This processes text transcribed on the phone; speech recognition and speech
synthesis are unchanged. `AUDIOREADER_OPENAI_MODEL` overrides the default,
and `AUDIOREADER_OPENAI_REASONING_EFFORT` controls reasoning. After correcting prompt/tool context and
evaluation fixtures, both models passed all 43 command cases and all nine
clarification conversations in the
[2026-09-22 comparison](gpt-6-luna-evaluation-2026-09-22.md#results-after-the-fixes).

Evaluate model changes with the [voice evaluation guide](../backend/evals/README.md).
Its synthetic cases check command and clarification behaviour; live runs incur
provider charges. Compare complete conversation usage, including tool/search
calls, rather than extrapolating prices from a single short response.
The optional OpenRouter provider retains its separately configured
`openai/gpt-5.6-luna` default.

The `openrouter` client speaks the OpenAI chat-completions format, so pointing
`AUDIOREADER_OPENROUTER_BASE_URL` elsewhere reaches OpenAI, DeepSeek direct,
Groq, or a local vLLM without new code.
