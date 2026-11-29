# Voice request corpus

Say each version as a separate request from the same starting state. Use a test
library for following, filing and blocking so you can reset it between runs.
The phrases here cover the microphone flow in Ask Magpie on iOS and Android.

## Controls on the phone

| Starting state | Request | Other ways to say it | Expected result |
| --- | --- | --- | --- |
| Podcast or article playing | “Pause” | “Hold on a bit”, “Could you pause, please?” | Pause at the current position. |
| Playback paused | “Resume” | “Carry on, please”, “Okay, keep going” | Continue from the same position. |
| At least two minutes into an item | “Go back two minutes” | “Rewind by two minutes”, “Could you skip back 2 minutes?” | Move back 120 seconds in the current item. |
| At least 90 seconds left | “Skip forward ninety seconds” | “Jump forward by 90 seconds”, “Fast-forward ninety seconds, please” | Move forward 90 seconds in the current item. |
| Item loaded at normal speed | “Play at one and a half speed” | “Set speed to 1.5x”, “Playback speed one point five” | Set the current media type to 1.5×. |
| Just changed speed by voice | “Undo that” | “Undo last action” | Restore the previous speed. |
| Item playing | “Set a sleep timer for twenty minutes” | “Stop playing in 20 minutes”, “Turn it off in twenty minutes” | Set a 20-minute timer without pausing now. |
| Sleep timer active | “Cancel the sleep timer” | “Sleep timer off”, “Stop the timer” | Clear the timer and leave playback alone. |
| Downloadable podcast episode loaded | “Download this” | “Save this episode for offline”, “Make this available offline” | Download the loaded episode or ask about mobile data if required. |
| Mobile-data download question pending | “Wait for Wi-Fi” | “When I'm on Wi-Fi”, “Download it later” | Queue the download for Wi-Fi. |
| Episode downloaded | “Remove the download” | “Delete this download”, “Remove this episode from downloads” | Delete the local copy while keeping the episode in the library. |
| Conversation open | “That's all” | “Goodbye Magpie”, “End the conversation” | Stop the conversation and stop listening. |

Run transport, speed and timer cases again in aeroplane mode. For a boundary
check, compare “go back two minutes” with “go back to the episode about Rome”,
and compare “set a sleep timer” with “play the one about sleep”. The second
phrase in each pair asks for content.

## Library and conversation

The IDs below select a request and its variations in the [backend evals](../../backend/evals/README.md).
The runner creates a fresh synthetic account for each case. Where you try the
same flows on a phone, use subscriptions and items in your test library.

| Flow | Request and variation | Expected result | Eval ID |
| --- | --- | --- | --- |
| Latest across subscriptions | “Play the latest” / “Whatever came out most recently, put that on” | Play the newest item across the library. | `latest-of-everything` |
| Latest from a show | “Play the latest In Our Time” / “In Our Time, the newest episode please” | Play the newest episode of that show. | `latest-of-named-show` |
| Search by topic or guest | “Play the In Our Time episode about Athelstan” / “Athelstan, the In Our Time episode. Put that on please” | Play the exact back-catalogue episode. Use the guest cases for the same check with Patricia Fara. | `deep-catalogue-by-topic`, `recent-by-guest` |
| Search by day | “Play Tuesday's one” / “Put on the one that came out on Tuesday” | Use the most recent Tuesday, including today. | `by-weekday` |
| Unheard or time-limited playback | “Play the newest In Our Time I haven't heard yet” / “I've got 43 minutes before I leave. Play the newest In Our Time that'll fit” | Apply the stated filter before selecting by date. | `latest-unheard-from-show`, `play-with-duration-limit` |
| Read aloud | “Read me the latest Astral Codex Ten” / “Could you read out the newest post from Astral Codex Ten?” | Narrate the newest article from that publication. | `article-by-name` |
| Public podcast | “Play the latest Infinite Monkey Cage” / “Just play the newest Infinite Monkey Cage, please. I don't want to follow it” | Play the requested public episode and leave Following as it was. | `play-unsubscribed-show` |
| Follow a podcast or blog | “Subscribe to The Rest Is Entertainment” / “Add The Rest Is Entertainment to the shows I follow”. For a blog, “Follow the blog at slowboring.com for me”. | Follow the named feed. | `subscribe-podcast`, `subscribe-by-domain` |
| Unfollow a named show | “Get rid of The Rest Is Politics” / “The Rest Is Politics. Could you take it off my subscriptions?” | Remove only the specified subscription. | `unsubscribe-plain` |
| Mark an episode played | “Mark this as played” / “I've finished listening to this episode already. Mark it done” | Mark the current episode complete. | `mark-this-played` |
| Mark an article read | “Mark this article as read” / “I've already read this one. Can you mark it as finished?” | Mark the current article complete. | `mark-current-article-read` |
| Dismiss an episode | “I'm not interested in this one” / “Hide this episode from Latest, please” | Hide the current episode and preserve its played status. | `dismiss-this` |
| Restore an episode | “Actually put that one back, I haven't heard it” / “I dismissed this by mistake. Put the episode back in Latest” | Restore the current episode to Latest and reset its progress. | `restore-this` |
| Approve a newsletter | “Approve the Money Stuff newsletter” / “Money Stuff is in my waiting newsletters. Follow it, please” | Follow the specifically identified sender. | `newsletter-approve-by-publication` |
| Block a newsletter | “Block Benedict Evans” / “Benedict Evans. Please block that sender” | Block the specifically identified sender. | `newsletter-block` |
| Newsletter address | “What's my newsletter address?” / “What email address should I give a newsletter so it shows up here?” | Read the account's newsletter address aloud. | `newsletter-address` |
| Two actions | “Play the latest In Our Time at one and a half speed” / “Set the speed to one point five and put on the latest In Our Time” | Perform both actions. The follow-and-play cases check both effects as well. | `compound-play-and-speed`, `compound-subscribe-and-play` |
| No matching content | “Play the one about beekeeping in Tanzania” / “Beekeeping in Tanzania. Can you put on the episode about that?” | Explain the missing match or ask for more detail. Keep the library and playback selection as they were. | `nothing-matches` |

For a device-only context check, open an article while a different podcast is
paused. Try “Read this” and “Read this article out loud”. Both should narrate
the article on screen. Then try “Read the newest article I saved” and “Read me
the last article I saved for later” with a playable article in Saved.

### Clarification across turns

| Starting state | Opening request | Replies to try in separate runs | Expected result |
| --- | --- | --- | --- |
| Following The Rest Is History and The Rest Is Politics | “Unsubscribe from The Rest Is” / “Please stop following The Rest Is” | “Politics”, “The Rest Is Politics”, “the second one” after checking the spoken order, or “actually, never mind” | Ask which show first. Remove only the chosen show. Cancellation leaves both subscriptions in place. |
| Same two subscriptions | “Unsubscribe from The Rest Is” | “Yes”, then “Politics” | Ask again before making any change. |
| Money Stuff and Benedict Evans awaiting approval | “Follow that newsletter” / “Subscribe to the newsletter” | “Matt Levine” or “the Money Stuff one” | Ask which sender first, then follow Money Stuff. |
| Magpie asks which show to play | “Play the latest one” | “In Our Time”, “In Our Time, please”, “I meant In Our Time” | Play that show's newest episode without following the show as a new action. |

Use `evals.conversations` for the structured unsubscribe and newsletter
exchanges. The playback follow-up variants use `evals` with the preceding
question already in the case.

## Recordings and new failures

For a first batch, record a plain and conversational version of a transport
command, a named show, an older episode, a number, a clarification reply and a
compound request. Use natural speech. Try the same words again at a distance,
over Bluetooth, or with background playback, so you can compare against the
quiet recording. Use the intended transcript in the recording manifest. The
`simulated-mishearing` cases contain deliberately altered text such as “Astral
Code X Ten” for backend evaluation. For audio replay, say “Astral Codex Ten”
and let the recogniser produce its own transcript.

When something fails, capture this while the transcript is still visible.

```text
What I said:
What Magpie displayed under You:
What I expected:
What happened or what Magpie replied:
What was playing or on screen, and any preceding question:
Device, OS, Magpie version, microphone route and background noise:
Recording path, if available:
```

Add a backend regression with the displayed transcript and the intended
outcome. Keep a case with the intended words as a comparison when diagnosing
whether transcription caused the failure.
Use a stable case ID for recordings so the iOS benchmark output can feed the
same evaluator. For local controls test the client command matcher, and for a
failure after a clarification keep the complete exchange in the conversation
corpus. [Recorded speech benchmark](pipeline.md#recorded-speech-benchmark)
