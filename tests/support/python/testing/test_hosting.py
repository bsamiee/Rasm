"""Requests and response lifetimes on loopback."""

from http import HTTPStatus
import socket
from threading import Event
from urllib.parse import urlparse

import anyio
from anyio.from_thread import BlockingPortal
import httpx2
import pytest

from rasm.testing.hosting import Answer, Hosted, Received

# --- [TESTS] ----------------------------------------------------------------------------


def test_hosted_captures_chunked_request_body_and_repeated_headers(hosted: Hosted) -> None:
    """Chunked bodies assemble completely and repeated field lines keep their order in both directions."""
    url, received = hosted(lambda request: Answer(status=HTTPStatus.CREATED, headers=tuple(("X-Echo", value) for name, value in request.header_items if name == "x-trace"), body=request.body.upper()))
    with httpx2.Client(base_url=url, trust_env=False) as client:
        response = client.post("/jobs%2Fsubmit?frame=7&frame=8&label=caf%C3%A9+noir", headers=((b"X-Trace", b"first"), (b"x-trace", b"caf\xe9")), content=iter((b"fra", b"me-7")))

    assert (response.status_code, response.headers.get_list("x-echo"), response.content) == (HTTPStatus.CREATED, ["first", "café"], b"FRAME-7")
    (request,) = received
    assert (request.method, request.path, request.headers["x-trace"], request.body) == ("POST", "/jobs/submit", "café", b"frame-7")
    assert (request.raw_path, request.query_string) == (b"/jobs%2Fsubmit", b"frame=7&frame=8&label=caf%C3%A9+noir")


def test_hosted_omits_an_incomplete_request_after_disconnect(hosted: Hosted) -> None:
    """A truncated upload leaves no captured request and the server still handles another connection."""
    url, received = hosted(lambda request: Answer(body=request.path.encode()))
    endpoint = urlparse(url)
    assert endpoint.hostname is not None
    assert endpoint.port is not None
    with socket.create_connection((endpoint.hostname, endpoint.port), timeout=5) as client, client.makefile("rb") as response:
        client.sendall(b"POST /partial HTTP/1.1\r\nHost: localhost\r\nContent-Length: 10\r\n\r\nfirst")
        client.shutdown(socket.SHUT_WR)
        response.read()

    response = httpx2.get(f"{url}/complete", trust_env=False)
    assert (response.status_code, response.content) == (HTTPStatus.OK, b"/complete")
    assert tuple(request.path for request in received) == ("/complete",)


def test_hosted_answer_gate_blocks_response_until_event_releases(hosted: Hosted, portal: BlockingPortal) -> None:
    """A gated response waits for release while the same server answers another request."""
    arrived = Event()
    headers_received = Event()
    release = portal.call(anyio.Event)

    def respond(request: Received) -> Answer:
        match request.path:
            case "/gated":
                arrived.set()
                return Answer(status=HTTPStatus.ACCEPTED, body=b"released", gate=release)
            case _:
                return Answer(body=b"independent")

    url, received = hosted(respond)

    async def gated_response() -> tuple[int, bytes]:
        async with httpx2.AsyncClient(base_url=url, trust_env=False) as client, client.stream("GET", "/gated") as response:
            headers_received.set()
            return response.status_code, await response.aread()

    gated = portal.start_task_soon(gated_response)
    assert arrived.wait(5)
    response = httpx2.get(f"{url}/independent", trust_env=False)
    assert (response.status_code, response.content) == (HTTPStatus.OK, b"independent")
    assert tuple(request.path for request in received) == ("/gated", "/independent")
    assert not headers_received.is_set()

    portal.call(release.set)
    assert gated.result(timeout=5) == (HTTPStatus.ACCEPTED, b"released")


def test_hosted_preserves_completed_request_when_peer_disconnects_before_gate_releases(hosted: Hosted, portal: BlockingPortal) -> None:
    """The peer reaches EOF with the gate closed, and its completed request stays in the capture."""
    arrived = Event()
    release = portal.call(anyio.Event)

    def respond(request: Received) -> Answer:
        arrived.set()
        return Answer(body=request.body, gate=release)

    url, received = hosted(respond)
    endpoint = urlparse(url)
    assert endpoint.hostname is not None
    assert endpoint.port is not None
    with socket.create_connection((endpoint.hostname, endpoint.port), timeout=5) as client:
        client.sendall(b"POST /complete HTTP/1.1\r\nHost: localhost\r\nContent-Length: 7\r\n\r\nentered")
        assert arrived.wait(5)
        client.shutdown(socket.SHUT_WR)
        assert client.recv(1) == b""

    (request,) = received
    assert (request.path, request.body) == ("/complete", b"entered")


def test_loopback_listeners_reach_tcp_and_hosted_teardown_closes_inflight_connections(pytester: pytest.Pytester) -> None:
    """Loopback permissions apply to requesting tests and fixture teardown closes active TCP streams."""
    pytester.makepyfile(
        test_loopback="""
        import socket
        import pytest
        from pytest_socket import SocketBlockedError

        def test_portal(portal):
            with socket.socket() as client:
                assert client.getsockname()[1] == 0

        def test_bound(loopback_socket):
            assert loopback_socket.getsockname()[0] == "127.0.0.1"
            with socket.create_connection(loopback_socket.getsockname(), timeout=5) as client:
                connection, _ = loopback_socket.accept()
                with connection, connection.makefile("rb") as input_stream:
                    client.sendall(b"ping")
                    assert input_stream.read(4) == b"ping"

        def test_other():
            with pytest.warns(UserWarning, match="A test tried to use socket.socket"), pytest.raises(SocketBlockedError):
                socket.socket()
    """,
        test_shutdown="""
        import socket
        from threading import Event
        from urllib.parse import urlparse

        import anyio
        import pytest

        from rasm.testing.hosting import Answer


        @pytest.fixture
        def client():
            with socket.socket() as connection:
                connection.settimeout(5)
                yield connection
                with connection.makefile("rb") as response:
                    assert b"late" not in response.read()


        def test_unreleased_gate_shutdown(client, hosted, portal):
            arrived = Event()
            never = portal.call(anyio.Event)

            def hold(_request):
                arrived.set()
                return Answer(status=200, body=b"late", gate=never)

            url, _ = hosted(hold)
            parsed = urlparse(url)
            client.connect((parsed.hostname, parsed.port))
            client.sendall(b"GET /stall HTTP/1.1\\r\\nHost: 127.0.0.1\\r\\n\\r\\n")
            assert arrived.wait(5)


        def test_unfinished_upload_shutdown(client, hosted):
            url, received = hosted(lambda request: Answer(body=b"late"))
            parsed = urlparse(url)
            client.connect((parsed.hostname, parsed.port))
            client.sendall(b"POST /stall HTTP/1.1\\r\\nHost: localhost\\r\\nContent-Length: 10\\r\\nExpect: 100-continue\\r\\n\\r\\n")
            with client.makefile("rb", buffering=0) as response:
                status = response.readline()
                assert status.split()[1] == b"100"
                assert any(line == b"\\r\\n" for line in response)
            client.sendall(b"first")
            assert received == []
    """,
    )
    pytester.runpytest_subprocess("--disable-plugin-autoload", "-p", "pytest_socket", "-p", "rasm.testing.plugin", "--disable-socket", "-W", "error", timeout=20).assert_outcomes(passed=5)
