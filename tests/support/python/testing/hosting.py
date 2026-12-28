"""HTTP servers on loopback that answer as a case states and keep what they were sent."""

from collections.abc import Callable, Generator, Iterator, Mapping, Sequence
from contextlib import contextmanager, ExitStack
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Thread
from types import MappingProxyType
from typing import override

import msgspec
import pytest

# --- [TYPES] ----------------------------------------------------------------------------

type Hosted = Callable[[Callable[[Received], Answer]], tuple[str, Sequence[Received]]]


class Received(msgspec.Struct, frozen=True, kw_only=True):
    """Request a server read whole, its path with the query, its header names in lower case and the values of a repeated one joined by commas."""

    method: str
    path: str
    headers: Mapping[str, str]
    body: bytes


class Answer(msgspec.Struct, frozen=True, kw_only=True):
    """Response a case gives a request."""

    status: int = HTTPStatus.OK
    headers: Mapping[str, str] = MappingProxyType({})
    body: bytes = b""


# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def _serving(answering: Callable[[Received], Answer], /) -> Generator[tuple[str, Sequence[Received]]]:
    received: list[Received] = []

    class Handler(BaseHTTPRequestHandler):
        @override
        def log_message(self, format: str, *args: object) -> None:
            """Leaves the request out of the output of a case, which reads it from the server."""

        def _body(self) -> bytes | None:
            """Read a body whole, chunk by chunk where its client states no length, or nothing of one its client cut off."""
            if "transfer-encoding" in self.headers:
                return b"".join(iter(lambda: self.rfile.read(int(self.rfile.readline(), 16) + 2)[:-2], b""))
            size = int(self.headers.get("content-length", 0))
            body = self.rfile.read(size)
            return body if len(body) == size else None

        def __getattr__(self, name: str) -> Callable[[], None]:
            """Answer a request of any method, which its class looks up as `do_<METHOD>`."""
            if name.startswith("do_"):
                return self._answer
            raise AttributeError(name)

        def _answer(self) -> None:
            if (body := self._body()) is None:
                return
            headers = {name.lower(): ", ".join(self.headers.get_all(name, ())) for name in self.headers}
            request = Received(method=self.command, path=self.path, headers=headers, body=body)
            received.append(request)
            answer = answering(request)
            self.send_response(answer.status)
            for name, value in {**answer.headers, "content-length": str(len(answer.body))}.items():
                self.send_header(name, value)
            self.end_headers()
            self.wfile.write(answer.body)

    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server, ExitStack() as cleanup:
        running = Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01})
        running.start()
        cleanup.callback(running.join)
        cleanup.callback(server.shutdown)
        yield f"http://127.0.0.1:{server.server_port}", received


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def hosted() -> Iterator[Hosted]:
    """Starts servers that answer each request through a function until the case ends, on a thread per request, each with its address and the requests it received in order."""
    with ExitStack() as servers:
        yield lambda answering: servers.enter_context(_serving(answering))


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def pytest_itemcollected(item: pytest.Item) -> None:
    """Opens TCP for the cases that host a server, as pytest-socket refuses it to every case."""
    match item:
        case pytest.Function(fixturenames=names) if hosted.name in names:
            item.add_marker(pytest.mark.enable_socket)
        case _:
            pass


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Answer", "Hosted", "Received"]
