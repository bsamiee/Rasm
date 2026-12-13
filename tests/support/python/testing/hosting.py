"""pytest plugin of the `hosting` extra: an event loop thread and the HTTP servers a test hosts on it, each on a loopback port answering from a function of the test."""

from collections.abc import Callable, Iterator, Mapping, Sequence
from contextlib import ExitStack
from datetime import timedelta
import functools
import socket
from typing import TypeIs

import anyio
from anyio.from_thread import BlockingPortal, start_blocking_portal
from anyio.itertools import accumulate, repeat, takewhile
from expression import option, Some
from hypercorn.asyncio import serve
from hypercorn.config import Config
from hypercorn.typing import ASGIReceiveCallable, ASGISendCallable, HTTPScope, Scope
import msgspec
import pytest

# --- [TYPES] ----------------------------------------------------------------------------

type Hosted = Callable[[Callable[[Received], Answer]], tuple[str, Sequence[Received]]]

# --- [MODELS] ---------------------------------------------------------------------------


class Received(msgspec.Struct, frozen=True, kw_only=True):
    """Request a hosted server received: method, path, headers under lower-case names, whole body, and the event loop clock when the body ended."""

    method: str
    path: str
    headers: Mapping[str, str]
    body: bytes
    at: timedelta


class Answer(msgspec.Struct, frozen=True, kw_only=True):
    """Response a hosted server sends once optional `gate` is set and `delay` has passed."""

    status: int = 200
    headers: Mapping[str, str] = {}
    body: bytes = b""
    delay: timedelta = timedelta()
    gate: anyio.Event | None = None


# --- [OPERATIONS] -----------------------------------------------------------------------


def _http(scope: Scope, /) -> TypeIs[HTTPScope]:
    return scope["type"] == "http"


def _hosting(stack: ExitStack, portal: BlockingPortal, answering: Callable[[Received], Answer], /) -> tuple[str, Sequence[Received]]:
    """Serves HTTP/1.1 and h2c on a loopback port the system picks, answering each request from `answering` on the portal's event loop, until the exit stack's scope ends.

    Returns:
        The server's base URL and the requests it received so far, in arrival order.
    """
    received: list[Received] = []
    stopped = portal.call(anyio.Event)

    async def waited(gate: anyio.Event | None, delay: timedelta, /) -> bool:
        """Waits for optional `gate` and `delay`, cancelling immediately when the server stops."""
        reached = False

        async def finish() -> None:
            nonlocal reached
            await option.of_optional(gate).amap(lambda ready: ready.wait())
            await Some(delay).filter(lambda duration: duration > timedelta()).amap(lambda duration: anyio.sleep(duration / timedelta(seconds=1)))
            reached = True
            waiting.cancel_scope.cancel()

        async def stop() -> None:
            await stopped.wait()
            waiting.cancel_scope.cancel()

        async with anyio.create_task_group() as waiting:
            waiting.start_soon(finish)
            waiting.start_soon(stop)
        return reached

    async def read_body(receive: ASGIReceiveCallable, /) -> bytes:
        async def chunk(prior: tuple[bytes, bool] | None, _: tuple[bytes, bool] | None, /) -> tuple[bytes, bool] | None:
            match prior:
                case _, True:
                    match await receive():
                        case {"type": "http.request", "body": bytes(value), "more_body": bool(more)}:
                            return value, more
                        case _:
                            return None
                case _:
                    return None

        async def present(part: tuple[bytes, bool] | None, /) -> bool:
            await anyio.lowlevel.checkpoint_if_cancelled()
            return part is not None

        chunks = accumulate(repeat(None), chunk, initial=(b"", True))
        return b"".join([part[0] async for part in takewhile(present, chunks) if part is not None])

    async def app(scope: Scope, receive: ASGIReceiveCallable, send: ASGISendCallable) -> None:
        match scope:
            case request_scope if _http(request_scope):
                body = await read_body(receive)
                request = Received(
                    method=request_scope["method"],
                    path=request_scope["path"],
                    headers={name.decode(): value.decode() for name, value in request_scope["headers"]},
                    body=body,
                    at=timedelta(seconds=anyio.current_time()),
                )
                received.append(request)
                answer = answering(request)
                match await waited(answer.gate, answer.delay):
                    case True:
                        await send({"type": "http.response.start", "status": answer.status, "headers": [(name.encode(), value.encode()) for name, value in answer.headers.items()]})
                        await send({"type": "http.response.body", "body": answer.body, "more_body": False})
                    case False:
                        return
            case _:
                return

    listener = socket.create_server(("127.0.0.1", 0))
    host, port = listener.getsockname()
    config = Config()
    config.bind, config.graceful_timeout = [f"fd://{listener.detach()}"], 0
    served = portal.start_task_soon(functools.partial(serve, app, config, shutdown_trigger=stopped.wait))
    stack.callback(served.result)
    stack.callback(portal.call, stopped.set)
    return f"http://{host}:{port}", received


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture
def portal() -> Iterator[BlockingPortal]:
    """Yields an event loop running on its own thread until the test ends, where the test hosts the servers it reaches over loopback."""
    with start_blocking_portal() as running:
        yield running


@pytest.fixture
def hosted(portal: BlockingPortal) -> Iterator[Hosted]:
    """Yields the start of an HTTP server answering from a function, which returns the server's base URL and the requests it received, each server stopped after the test."""
    with ExitStack() as stack:
        yield functools.partial(_hosting, stack, portal)


@pytest.fixture
def loopback_socket() -> Iterator[socket.socket]:
    """Yields a listening socket bound to an ephemeral loopback port."""
    with socket.create_server(("127.0.0.1", 0)) as listener:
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
