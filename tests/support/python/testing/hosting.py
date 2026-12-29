"""HTTP servers on loopback that answer as a case states and keep what they were sent."""

from collections.abc import Callable, Iterator, Mapping, Sequence
from contextlib import ExitStack
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Lock, Thread
from types import MappingProxyType
from typing import override

import msgspec
import pytest

# --- [TYPES] ----------------------------------------------------------------------------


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


class Hosted(ExitStack):
    """Loopback servers that close with the case."""

    def __call__(self, *answers: Answer, respond: Callable[[Received], Answer | None] = lambda _: Answer()) -> tuple[str, Sequence[Received]]:
        """Serve the answers in order, then call `respond` for each request. A callback returning nothing closes the connection without a response."""
        order, pending = Lock(), iter(answers)
        received: list[Received] = []

        class Handler(BaseHTTPRequestHandler):
            @override
            def log_message(self, format: str, *args: object) -> None:
                """Leaves the request out of the output of a case, which reads it from the server."""

            def _body(self) -> bytes | None:
                """Read a body whole, chunk by chunk where its client states no length, or nothing of one its client cut off."""
                if "transfer-encoding" in self.headers:
                    chunks = bytearray()
                    for line in iter(self.rfile.readline, b""):
                        size = int(line.partition(b";")[0], 16)
                        if not size:
                            return bytes(chunks)
                        chunks.extend(self.rfile.read(size))
                        if self.rfile.read(2) != b"\r\n":
                            return None
                    return None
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
                with order:
                    received.append(request)
                    reply = next(pending, None)
                if (answer := reply or respond(request)) is None:
                    return
                self.send_response(answer.status)
                for name, value in {**answer.headers, "content-length": str(len(answer.body))}.items():
                    self.send_header(name, value)
                self.end_headers()
                self.wfile.write(answer.body)

        host = "127.0.0.1"
        server = self.enter_context(ThreadingHTTPServer((host, 0), Handler))
        server.daemon_threads = False
        running = Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01})
        running.start()
        self.callback(running.join)
        self.callback(server.shutdown)
        return f"http://{host}:{server.server_port}", received


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def hosted() -> Iterator[Hosted]:
    """Start servers that record the requests they receive and answer each on its own thread."""
    with Hosted() as servers:
        yield servers


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def pytest_itemcollected(item: pytest.Item) -> None:
    """Opens TCP for the cases that host a server, as pytest-socket refuses it to every case."""
    if isinstance(item, pytest.Function) and hosted.name in item.fixturenames:
        item.add_marker(pytest.mark.enable_socket)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Answer", "Hosted", "Received"]
