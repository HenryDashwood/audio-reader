import asyncio
import json
import os
from pathlib import Path

from httpx import ASGITransport, AsyncClient

from audioreader.auth.dependencies import get_current_user
from audioreader.db import get_session
from audioreader.llm.openai_responses import ResponseCompleted
from audioreader.llm.provider import get_conversation_llm_client
from audioreader.main import create_app


class StreamedQuestion:
    async def stream(self, **kwargs):
        yield ResponseCompleted(
            {
                "output": [
                    {
                        "type": "function_call",
                        "name": "ask_clarification",
                        "call_id": "question",
                        "arguments": json.dumps(
                            {
                                "action": "other",
                                "target_ids": [],
                                "question": "Which show would you like?",
                                "remaining_request": "Choose a show",
                            }
                        ),
                    }
                ]
            }
        )


class ContractRecorder:
    def __init__(self, client: AsyncClient):
        self.client = client
        self.exchanges: list[dict[str, object]] = []

    async def __call__(
        self, name: str, method: str, path: str, body: dict[str, object] | None = None, status: int = 200
    ):
        response = await self.client.request(method, path, json=body)
        assert response.status_code == status, (name, response.status_code, response.text)
        self.record(name, method, path, body, response)
        return response.json() if response.content else None

    def record(self, name, method, path, body, response):
        self.exchanges.append(
            dict(
                name=name, method=method, path=path, request=body, status=response.status_code, response=response.text
            )
        )

    async def streamed_question(self, session, user, body):
        app = create_app()
        app.dependency_overrides[get_session] = lambda: session
        app.dependency_overrides[get_current_user] = lambda: user
        app.dependency_overrides[get_conversation_llm_client] = StreamedQuestion

        async with AsyncClient(transport=ASGITransport(app=app), base_url="http://test") as streaming:
            response = await streaming.post("/command/stream", json=body)
        assert response.status_code == 200, response.text
        envelopes = [json.loads(line) for line in response.text.splitlines() if line]
        results = [item["response"] for item in envelopes if item["type"] == "result"]
        assert len(results) == 1 and results[0]["expects_reply"] is True
        self.record("stream", "POST", "/command/stream", body, response)
        return results[0]

    async def export(self, variable: str):
        if output := os.environ.get(variable):
            await asyncio.to_thread(Path(output).write_text, json.dumps(self.exchanges, indent=2) + "\n")
