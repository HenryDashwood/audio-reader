from typing import Any

from audioreader.commands import clarifications


def function_tool(name, description, properties, *, required=None):
    return {
        "type": "function",
        "name": name,
        "description": description,
        "strict": True,
        "parameters": {
            "type": "object",
            "properties": properties,
            "required": list(properties) if required is None else required,
            "additionalProperties": False,
        },
    }


TOOLS: list[dict[str, Any]] = [
    {"type": "web_search"},
    function_tool(
        "search_podcast_directory",
        "Search the public podcast directory for a podcast. Use this only when the requested "
        "thing is a podcast; do not use it for a newsletter, blog, publication, Substack, "
        "or a person's writing. Returns candidates for you to interpret.",
        {"query": {"type": "string"}},
    ),
    function_tool(
        "search_publication_directory",
        "Search Substack's directory and the written feeds other Magpie listeners follow for a "
        "newsletter, blog, Substack or other publication by name. Use this before web search "
        "for anything written. Only publications whose name or writer contains every word of "
        "the query are returned. Returns candidates for you to interpret.",
        {"query": {"type": "string"}},
    ),
    function_tool(
        "inspect_publication",
        "Inspect a website or feed URL and return its verified canonical feed and title. "
        "Use a URL supplied by the user or returned by web or podcast search; never guess or "
        "invent a hostname from a name.",
        {"url": {"type": "string"}},
    ),
    function_tool(
        "subscribe_to_feed",
        "Subscribe the user to a verified podcast or publication feed URL returned by "
        "inspect_publication, the podcast directory or the publication directory. "
        "Never construct or guess the URL.",
        {"feed_url": {"type": "string"}},
    ),
    function_tool(
        "unsubscribe_from_feed",
        "Unsubscribe from one of the user's supplied feed IDs.",
        {"feed_id": {"type": "integer"}},
    ),
    function_tool(
        "approve_newsletter",
        "Follow a newsletter sender that is waiting for the user's answer, by its listed newsletter ID.",
        {"newsletter_id": {"type": "integer"}},
    ),
    function_tool(
        "block_newsletter",
        "Refuse a newsletter sender that is waiting for the user's answer, by its listed newsletter ID. "
        "Its messages are deleted and anything it sends later is dropped.",
        {"newsletter_id": {"type": "integer"}},
    ),
    function_tool(
        "sign_up_for_newsletter",
        "Sign the user's private newsletter address up to the newsletter on a website that has no feed. "
        "Use a URL supplied by the user or returned by web search; never guess one.",
        {"url": {"type": "string"}},
    ),
    function_tool(
        "read_newsletter_address",
        "Say the user's private newsletter address, the one to give a newsletter when signing up.",
        {},
    ),
    function_tool(
        "load_show_episodes",
        "Load a podcast/publication by feed URL without subscribing, and return episodes to choose from.",
        {"feed_url": {"type": "string"}, "episode_query": {"type": ["string", "null"]}},
    ),
    function_tool("play_episode", "Play one of the supplied episode IDs.", {"episode_id": {"type": "integer"}}),
    function_tool(
        "set_playback_speed", "Set playback speed between 0.5 and 3.0 times normal.", {"speed": {"type": "number"}}
    ),
    function_tool(
        "file_episode",
        "Mark an episode played, dismiss it from Latest, or restore it. Restore sets both "
        "completed and dismissed to false and resets playback/reading progress to the beginning. "
        "It is safe to repeat "
        "when both flags are already false; carry out an explicit restore request in that case too.",
        {
            "episode_id": {"type": "integer"},
            "action": {"type": "string", "enum": ["mark_played", "dismiss", "restore"]},
        },
    ),
    function_tool(
        "search_library",
        "Search subscriptions and saved articles by topic, unheard status, kind and duration. "
        "Set saved_only for articles the user saved. "
        "Unknown durations cannot satisfy a maximum.",
        {
            "query": {"type": "string"},
            "unheard": {"type": "boolean"},
            "saved_only": {"type": "boolean"},
            "kind": {"type": ["string", "null"], "enum": ["article", "audio", None]},
            "max_seconds": {"type": ["integer", "null"]},
        },
        required=["query", "unheard", "kind", "max_seconds", "saved_only"],
    ),
    function_tool(
        "undo_last_action",
        "Undo the last voice filing or RSS subscription change. Does not undo email submissions.",
        {},
    ),
    function_tool(
        "ask_clarification",
        "Save an unresolved action and ask one answerable question. No action runs yet.",
        {
            "action": {"type": "string", "enum": clarifications.ACTIONS},
            "target_ids": {"type": "array", "items": {"type": "integer"}},
            "question": {"type": "string"},
            "remaining_request": {
                "type": "string",
                "description": "Later steps, or empty. For other, the entire unfinished request.",
            },
        },
    ),
    function_tool(
        "finish_response",
        "Report a limitation or an informational answer without taking an action.",
        {
            "status": {"type": "string", "enum": ["completed", "not_found", "unsupported", "failed"]},
            "message": {"type": "string"},
        },
    ),
    function_tool(
        "play_matching_episode",
        "Filter the library and play a matching episode. Code calculates dates and selects latest/oldest. "
        "Use for date, latest, unheard, duration and kind requirements instead of choosing an episode ID.",
        {
            "feed_id": {
                "type": ["integer", "null"],
                "description": "Verified show ID for a named show; null means the whole library, not the last show.",
            },
            "query": {"type": "string", "description": "Topic/title terms only, without the show name or date words."},
            "day": {
                "type": ["string", "null"],
                "description": "Null unless a calendar day was requested. Latest alone means null.",
            },
            "order": {"type": "string", "enum": ["latest", "oldest", "any"]},
            "unheard": {"type": "boolean"},
            "saved_only": {"type": "boolean"},
            "kind": {"type": ["string", "null"], "enum": ["article", "audio", None]},
            "max_seconds": {"type": ["integer", "null"]},
        },
    ),
]

# Single actions return immediately. Compound requests explicitly continue
# after an action, preserving the fast path without throwing away later work.
ACTION_TOOLS = {
    "undo_last_action",
    "subscribe_to_feed",
    "unsubscribe_from_feed",
    "approve_newsletter",
    "block_newsletter",
    "sign_up_for_newsletter",
    "read_newsletter_address",
    "play_episode",
    "play_matching_episode",
    "set_playback_speed",
    "file_episode",
}
for _tool in TOOLS:
    if _tool.get("name") in ACTION_TOOLS:
        _tool["parameters"]["properties"]["continue_request"] = {
            "type": "boolean",
            "description": (
                "True if any part of this request still needs another tool after this action; "
                "false only for the last action."
            ),
        }
        _tool["parameters"]["required"].append("continue_request")
