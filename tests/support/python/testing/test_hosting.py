"""Requests a hosted server hands to a case, as one read wrong would blame the client under test."""

from http import HTTPStatus
import socket
from urllib.parse import urlsplit

from rasm.testing.hosting import Answer, Hosted

# --- [OPERATIONS] -----------------------------------------------------------------------


def _sent(url: str, request: bytes, /) -> bytes:
    """Send a request as it is, end the sending side, and read the answer to its end."""
    host, port = urlsplit(url).netloc.split(":")
    with socket.create_connection((host, int(port)), timeout=5) as client, client.makefile("rb") as answer:
        client.sendall(request)
        client.shutdown(socket.SHUT_WR)
        return answer.read()


# --- [TESTS] ----------------------------------------------------------------------------


def test_a_request_arrives_whole_and_its_answer_as_stated(hosted: Hosted) -> None:
    """RFC 9112 sends a body of no stated length in chunks, and RFC 9110 joins the lines of one field by commas."""
    url, received = hosted(respond=lambda request: Answer(status=HTTPStatus.CREATED, headers={"x-echo": request.headers["x-trace"]}, body=request.body.upper()))
    lines = b"PUT /jobs%2Fsubmit?frame=7&frame=8 HTTP/1.1", b"X-Trace: first", b"x-trace: second", b"Transfer-Encoding: chunked", b"", b"3", b"fra", b"4", b"me-7", b"0", b"", b""
    head, _, body = _sent(url, b"\r\n".join(lines)).partition(b"\r\n\r\n")
    status, *headers = head.split(b"\r\n")
    assert (status.split()[1], body) == (b"201", b"FRAME-7")
    assert b"x-echo: first, second" in headers
    (request,) = received
    assert (request.method, request.path, request.body) == ("PUT", "/jobs%2Fsubmit?frame=7&frame=8", b"frame-7")


def test_a_request_cut_off_in_its_body_is_none(hosted: Hosted) -> None:
    """A client that leaves halfway has sent nothing a case can judge, and the server answers the next."""
    url, received = hosted(respond=lambda request: Answer(body=request.path.encode()))
    assert _sent(url, b"POST /cut HTTP/1.1\r\nContent-Length: 10\r\n\r\nfirst") == b""
    assert _sent(url, b"GET /whole HTTP/1.1\r\n\r\n").endswith(b"\r\n\r\n/whole")
    assert [request.path for request in received] == ["/whole"]
