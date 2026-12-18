"""Host scripted HTTP servers on loopback for pytest."""

from collections.abc import Callable, Iterator, Mapping, Sequence
from contextlib import ExitStack
from datetime import timedelta
import functools
from http import HTTPStatus
from io import BytesIO
import socket
from typing import override

import anyio
from anyio.from_thread import BlockingPortal, start_blocking_portal
from hypercorn.asyncio import serve
from hypercorn.config import Config, Sockets
from hypercorn.typing import ASGIReceiveCallable, ASGISendCallable, Scope
import msgspec
import pytest

# --- [TYPES] ----------------------------------------------------------------------------

type Hosted = Callable[[Callable[[Received], Answer]], tuple[str, Sequence[Received]]]

# --- [CONSTANTS] ------------------------------------------------------------------------

_LOOPBACK = ("127.0.0.1", 0)

# --- [MODELS] ---------------------------------------------------------------------------


class Received(msgspec.Struct, frozen=True, kw_only=True):
    """Complete request with ordered field lines and the event loop time at body completion.

    Header names are lowercase. `headers` gives each field's last value, and `header_items` preserves repeated fields.
    """

    method: str
    path: str
    headers: Mapping[str, str]
    header_items: tuple[tuple[str, str], ...]
    body: bytes
    at: timedelta


class Answer(msgspec.Struct, frozen=True, kw_only=True):
    """Response sent after an optional gate and delay, with ordered field lines or a header mapping."""

    status: int = HTTPStatus.OK
    headers: Mapping[str, str] | Sequence[tuple[str, str]] = ()
    body: bytes = b""
    delay: timedelta = timedelta()
    gate: anyio.Event | None = None


class _LoopbackConfig(Config):
    def __init__(self, listener: socket.socket, /) -> None:
        self.listener = listener
        self.graceful_timeout = 0

    @override
    def create_sockets(self) -> Sockets:
        return Sockets(secure_sockets=[], insecure_sockets=[self.listener], quic_sockets=[])


# --- [OPERATIONS] -----------------------------------------------------------------------


async def _read_body(receive: ASGIReceiveCallable, /) -> bytes | None:
    with BytesIO() as body:
        while True:
            event = await receive()
            if event["type"] == "http.disconnect":
                return None
            if event["type"] != "http.request":
                raise RuntimeError(f"Unexpected HTTP request event {event['type']}")
            body.write(event["body"])
            if not event["more_body"]:
                return body.getvalue()


async def _respond(receive: ASGIReceiveCallable, send: ASGISendCallable, answer: Answer, /) -> None:
    async def ready() -> None:
        if answer.gate is not None:
            await answer.gate.wait()
        if answer.delay > timedelta():
            await anyio.sleep(answer.delay.total_seconds())

    if answer.gate is not None or answer.delay > timedelta():
        async with anyio.as_completed(ready(), receive()) as completed:
            if await (await completed.receive()) is not None:
                return

    headers = answer.headers.items() if isinstance(answer.headers, Mapping) else answer.headers
    await send({"type": "http.response.start", "status": answer.status, "headers": [(name.encode("ascii"), value.encode("latin-1")) for name, value in headers]})
    await send({"type": "http.response.body", "body": answer.body, "more_body": False})


def _hosting(stack: ExitStack, portal: BlockingPortal, answering: Callable[[Received], Answer], /) -> tuple[str, Sequence[Received]]:
    received: list[Received] = []

    async def app(scope: Scope, receive: ASGIReceiveCallable, send: ASGISendCallable) -> None:
        if scope["type"] == "lifespan":
            await receive()
            await send({"type": "lifespan.startup.complete"})
            await receive()
            await send({"type": "lifespan.shutdown.complete"})
        elif scope["type"] == "http" and (body := await _read_body(receive)) is not None:
            at = timedelta(seconds=anyio.current_time())
            headers = tuple((name.decode("ascii").lower(), value.decode("latin-1")) for name, value in scope["headers"])
            request = Received(method=scope["method"], path=scope["path"], headers=dict(headers), header_items=headers, body=body, at=at)
            received.append(request)
            await _respond(receive, send, answering(request))

    with ExitStack() as starting:
        listener = starting.enter_context(socket.create_server(_LOOPBACK))
        host, port = listener.getsockname()
        stopped = portal.call(anyio.Event)
        served = portal.start_task_soon(functools.partial(serve, app, _LoopbackConfig(listener), shutdown_trigger=stopped.wait, mode="asgi"))
        starting.callback(served.result)
        starting.callback(portal.call, stopped.set)
        stack.enter_context(starting.pop_all())
    return f"http://{host}:{port}", received


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture
def portal() -> Iterator[BlockingPortal]:
    """Yields an event loop running on its own thread until the test ends, where the test hosts the servers it reaches over loopback."""
    with start_blocking_portal() as running:
        yield running


@pytest.fixture
def hosted(portal: BlockingPortal) -> Iterator[Hosted]:
    """Start loopback HTTP/1.1 and h2c servers and record completed requests in body completion order."""
    with ExitStack() as stack:
        yield functools.partial(_hosting, stack, portal)


@pytest.fixture
def loopback_socket() -> Iterator[socket.socket]:
    """Yields a listening socket bound to an ephemeral loopback port."""
    with socket.create_server(_LOOPBACK) as listener:
        yield listener


def pytest_itemcollected(item: pytest.Item) -> None:
    """Opens TCP for each test requesting the event loop thread and leaves every other test refused by pytest-socket."""
    match item:
        case pytest.Function(fixturenames=names) if not {portal.name, hosted.name, loopback_socket.name}.isdisjoint(names):
            item.add_marker(pytest.mark.enable_socket)
        case _:
            pass


# --- [EXPORTS] --------------------------------------------------------------------------


__all__ = ["Answer", "Hosted", "Received"]
