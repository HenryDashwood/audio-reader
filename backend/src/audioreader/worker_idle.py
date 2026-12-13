"""Process-local wakeups backed by bounded polling for other replicas."""

import asyncio


class WorkerIdle:
    def __init__(self, interval: int):
        self.interval = interval
        self.delay = interval
        self.event = asyncio.Event()

    def wake(self):
        self.event.set()

    async def wait(self, worked: bool):
        if worked:
            # Retain the normal provider pacing even if more work arrived.
            self.delay = self.interval
            self.event.clear()
            await asyncio.sleep(self.interval)
            return
        try:
            async with asyncio.timeout(self.delay):
                await self.event.wait()
            self.delay = self.interval
        except TimeoutError:
            self.delay = min(30, self.delay * 2)
        self.event.clear()
