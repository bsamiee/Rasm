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
from anyio.itertools import repeat
from hypercorn.asyncio import serve
from hypercorn.config import Config, Sockets
from hypercorn.typing import ASGIReceiveCallable, ASGISendCallable, Scope
import msgspec
import pytest

# --- [TYPES] ----------------------------------------------------------------------------

type Hosted = Callable[[Callable[[Received], Answer]], tuple[str, Sequence[Received]]]
type _Headers = Mapping[str, str] | Sequence[tuple[str, str]]

# --- [CONSTANTS] ------------------------------------------------------------------------

_LOOPBACK = ("127.0.0.1", 0)

# --- [MODELS] ---------------------------------------------------------------------------


class Received(msgspec.Struct, frozen=True, kw_only=True):
    """Complete request with ordered field lines and the event loop time at body completion.

    Header names are lowercase. `headers` gives each field's last value, and `header_items` preserves repeated fields.
    """

    method: str
    path: str
    raw_path: bytes
    query_string: bytes
    header_items: tuple[tuple[str, str], ...]
    body: bytes
    at: timedelta

    @property
    def headers(self) -> Mapping[str, str]:
        """The last value of each request header."""
        return dict(self.header_items)


class Answer(msgspec.Struct, frozen=True, kw_only=True):
    """Response sent after an optional gate and delay, with ordered field lines or a header mapping."""

    status: int = HTTPStatus.OK
    headers: _Headers = ()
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
        async for event in (await receive() async for _ in repeat(None)):
            match event:
                case {"type": "http.disconnect"}:
                    return None
                case {"type": "http.request", "body": bytes(chunk), "more_body": bool(more_body)}:
                    body.write(chunk)
                    match more_body:
                        case False:
                            return body.getvalue()
                        case True:
                            pass
                case _:
                    raise RuntimeError(f"Unexpected HTTP request event {event['type']}")
    return None


async def _respond(receive: ASGIReceiveCallable, send: ASGISendCallable, answer: Answer, /) -> None:
    async def send_answer() -> None:
        fields = answer.headers
        headers = fields.items() if isinstance(fields, Mapping) else fields
        await send({"type": "http.response.start", "status": answer.status, "headers": [(name.lower().encode("ascii"), value.encode("latin-1")) for name, value in headers]})
        await send({"type": "http.response.body", "body": answer.body, "more_body": False})

    match answer.gate, answer.delay.total_seconds():
        case None, delay if delay <= 0:
            await send_answer()
        case gate, delay:
            async with anyio.create_task_group() as waiting:

                async def disconnect() -> None:
                    await receive()
                    waiting.cancel_scope.cancel()

                waiting.start_soon(disconnect)
                match gate:
                    case anyio.Event():
                        await gate.wait()
                    case None:
                        pass
                match delay:
                    case seconds if seconds > 0:
                        await anyio.sleep(seconds)
                await send_answer()
                waiting.cancel_scope.cancel()


def _hosting(stack: ExitStack, portal: BlockingPortal, answering: Callable[[Received], Answer], /) -> tuple[str, Sequence[Received]]:
    received: list[Received] = []
    active: set[anyio.CancelScope] = set()
    stopped = portal.call(anyio.Event)

    def stop() -> None:
        stopped.set()
        for request in active:
            request.cancel()

    async def app(scope: Scope, receive: ASGIReceiveCallable, send: ASGISendCallable) -> None:
        match scope:
            case {"type": "lifespan"}:
                await receive()
                await send({"type": "lifespan.startup.complete"})
                await receive()
                await send({"type": "lifespan.shutdown.complete"})
            case {"type": "http"} if scope["type"] == "http" and not stopped.is_set():
                with anyio.CancelScope() as lifetime:
                    active.add(lifetime)
                    try:
                        match await _read_body(receive):
                            case bytes(body):
                                request = Received(
                                    method=scope["method"],
                                    path=scope["path"],
                                    raw_path=scope["raw_path"],
                                    query_string=scope["query_string"],
                                    header_items=tuple((name.decode("ascii").lower(), value.decode("latin-1")) for name, value in scope["headers"]),
                                    body=body,
                                    at=timedelta(seconds=anyio.current_time()),
                                )
                                received.append(request)
                                await _respond(receive, send, answering(request))
                            case None:
                                pass
                    finally:
                        active.remove(lifetime)
            case _:
                pass

    with ExitStack() as starting:
        listener = starting.enter_context(socket.create_server(_LOOPBACK))
        host, port = listener.getsockname()
        served = portal.start_task_soon(functools.partial(serve, app, _LoopbackConfig(listener), shutdown_trigger=stopped.wait, mode="asgi"))
        starting.callback(served.result)
        starting.callback(portal.call, stop)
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
