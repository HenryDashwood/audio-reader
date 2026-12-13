# Newsletters by email

## Delivery and approval

`GET /newsletters/address` issues a private address on first use.
[Cloudflare Email Routing and the Worker](../cloudflare/email-worker/README.md)
forward mail to the backend. See [configuration](configuration.md) for limits
and retention. New senders appear in `GET /newsletters/pending`. Approve or
block them with `POST /newsletters/{id}/approve` or `/block`. An approved sender
becomes a private, unpolled feed. Blocked mail is discarded on arrival.

## Signup and verification

`POST /newsletters/signups` and the voice tool `sign_up_for_newsletter` submit
the private address through Substack or Ghost APIs or a publisher's form.
If a site requires an account or CAPTCHA, the reply supplies the address for
manual signup. During the signup window, Magpie follows confirmation links
and approves the first matching issue automatically. Forwarded mail and
shared domains alone cannot establish a match.

Substack requires a sign-in email for the first subscription. Magpie requests
it via `POST https://substack.com/api/v1/email-login` and recognises it by
subject because the publication sending it can vary. Codes and sign-in emails
stay in raw storage until expiry and never appear as issues.

## Companion feeds

On approval and after polling, Magpie looks for a matching RSS feed using the
Substack List-ID, issue link, signup site or sender domain. For the latter two,
the feed name must match the publication. Without a feed, Magpie uses site
artwork and retries after `AUDIOREADER_NEWSLETTER_COMPANION_RETRY_DAYS`.

The companion supplies metadata and archive posts. It stays polled and exempt
from pruning. An existing or new RSS subscription folds into the newsletter.
Latest includes emailed issues and new RSS posts since linking. Email wins
when both exist because a paid post may have only a preview in RSS.
Use [newsletter repair](../backend/scripts/newsletter_repair.py) to undo a wrong match
or reopen a signup.

## Unsubscribe and forwarding

Unfollowing or blocking a newsletter asks the sender to stop, using the
List-Unsubscribe address in its latest issue: a one-click POST (RFC 8058)
when the sender takes one, otherwise a visit to the link as she would make
from an email. A sender that does not accept is asked again once a day by
the poll loop until it does. The newsletter and its issues are kept for
`AUDIOREADER_NEWSLETTER_PENDING_RETENTION_DAYS` (default 30) but out of
sight, so following it again within that time finds everything still there,
and a sender that keeps writing anyway comes back as a fresh question rather
than as silence.

A newsletter can also reach her address by way of another inbox — a paid
subscription under her main email, with a forwarding rule there. Mail that
arrives with a rule's headers, addressed to another inbox, or forwarded by
hand under a "Fwd:" subject is filed under the original sender and marked
forwarded. Such a sender is never asked to stop, since the unsubscribe link
in its mail is the other inbox's subscription; the app and the voice reply
say to remove the rule there instead. Gmail's question whether the address
will take forwarded mail is answered yes on arrival: its link opens a page
whose Confirm button is an empty POST to that page, and the backend presses
it. Anything other than that page leaves the message waiting for her, code
in the subject.
