"""Host scripted HTTP servers on loopback for pytest."""

from collections.abc import Callable, Iterator, Mapping, Sequence
from contextlib import ExitStack
from datetime import timedelta
import functools
from http import HTTPStatus
from io import BytesIO
import socket
from typing import override, TypeIs

import anyio
from anyio.from_thread import BlockingPortal, start_blocking_portal
from anyio.itertools import repeat
from expression import option, Some
from expression.collections import seq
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


def _is_mapping(headers: _Headers, /) -> TypeIs[Mapping[str, str]]:
    return isinstance(headers, Mapping)


async def _read_body(receive: ASGIReceiveCallable, /) -> bytes | None:
    with BytesIO() as body:
        async for event in (await receive() async for _ in repeat(None)):
            match event:
                case {"type": "http.disconnect"}:
                    return None
                case {"type": "http.request", "body": bytes(chunk), "more_body": True}:
                    body.write(chunk)
                case {"type": "http.request", "body": bytes(chunk), "more_body": False}:
                    body.write(chunk)
                    return body.getvalue()
                case _:
                    raise RuntimeError(f"Unexpected HTTP request event {event['type']}")
    return None


async def _respond(receive: ASGIReceiveCallable, send: ASGISendCallable, answer: Answer, /) -> None:
    gate = answer.gate
    delay = answer.delay.total_seconds()

    match gate, delay:
        case None, seconds if seconds <= 0:
            pass
        case _:
            with anyio.CancelScope() as disconnected:

                async def disconnect() -> None:
                    await receive()
                    disconnected.cancel()

                async with anyio.create_task_group() as waiting:
                    waiting.start_soon(disconnect)
                    await option.of_optional(gate).amap(lambda event: event.wait())
                    await Some(delay).filter(lambda seconds: seconds > 0).amap(anyio.sleep)
                    waiting.cancel_scope.cancel()
            match disconnected.cancel_called:
                case True:
                    return
                case False:
                    pass

    fields = answer.headers
    headers = fields.items() if _is_mapping(fields) else fields
    await send({"type": "http.response.start", "status": answer.status, "headers": [(name.lower().encode("ascii"), value.encode("latin-1")) for name, value in headers]})
    await send({"type": "http.response.body", "body": answer.body, "more_body": False})


def _hosting(stack: ExitStack, portal: BlockingPortal, answering: Callable[[Received], Answer], /) -> tuple[str, Sequence[Received]]:
    received: list[Received] = []
    active: set[anyio.CancelScope] = set()
    stopped = portal.call(anyio.Event)

    def stop() -> None:
        stopped.set()
        seq.iter(lambda request: request.cancel())(active)

    async def app(scope: Scope, receive: ASGIReceiveCallable, send: ASGISendCallable) -> None:
        match scope:
            case {"type": "lifespan"}:
                await receive()
                await send({"type": "lifespan.startup.complete"})
                await receive()
                await send({"type": "lifespan.shutdown.complete"})
            case request_scope if request_scope["type"] == "http" and not stopped.is_set():
                with anyio.CancelScope() as lifetime:
                    active.add(lifetime)
                    try:
                        match await _read_body(receive):
                            case bytes(body):
                                at = timedelta(seconds=anyio.current_time())
                                headers = tuple((name.decode("ascii").lower(), value.decode("latin-1")) for name, value in request_scope["headers"])
                                request = Received(
                                    method=request_scope["method"],
                                    path=request_scope["path"],
                                    raw_path=request_scope["raw_path"],
                                    query_string=request_scope["query_string"],
                                    header_items=headers,
                                    body=body,
                                    at=at,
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


# --- [EXPORTS] --------------------------------------------------------------------------


__all__ = ["Answer", "Hosted", "Received"]
