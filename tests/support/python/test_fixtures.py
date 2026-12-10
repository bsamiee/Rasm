"""Outcomes, fault assertions, and loopback HTTP hosting of `rasm_testing`."""

from enum import StrEnum
import socket
from urllib.parse import urlparse

import anyio
from anyio.from_thread import BlockingPortal
from expression import Error, Ok
import pytest

from rasm_records import Fault, Outcome, Reason
from rasm_testing import hosting, raised, refused, settled
from rasm_testing.hosting import Answer, Hosted, Received

hosted = hosting.hosted
portal = hosting.portal

# --- [TYPES] ----------------------------------------------------------------------------


class _DomainReason(StrEnum):
    """Distinct reason enum sharing a template with `Reason.FAILED` to test identity matching."""

    SAME_TEXT = Reason.FAILED.value


# --- [OPERATIONS] -----------------------------------------------------------------------


def _exchange(url: str, raw_request: bytes, /) -> bytes:
    """Sends one raw HTTP/1.0 request over TCP and reads until the server closes the connection."""
    parsed = urlparse(url)
    assert parsed.hostname is not None
    assert parsed.port is not None
    with socket.create_connection((parsed.hostname, parsed.port), timeout=5.0) as connection:
        connection.sendall(raw_request)
        chunks = list[bytes]()
        while chunk := connection.recv(4096):
            chunks.append(chunk)
    return b"".join(chunks)


@pytest.mark.parametrize("outcome, expected", [(Ok(42), 42), (Ok(""), ""), (Ok(None), None)], ids=["int", "empty-str", "none"])
def test_settled_and_raised_return_ok_values(outcome: Outcome[object], expected: object) -> None:
    """Both `settled` and `raised` pass through every `Ok` payload unchanged."""
    assert settled(outcome) == expected
    assert raised(outcome) == expected


def test_settled_fails_with_all_fault_messages() -> None:
    """`settled` reports every accumulated fault message without internal traceback noise."""
    faults = (*Fault.of(Reason.OUTSIDE, "width", -1, member="> 0"), *Fault.of(Reason.ABSENT, "scene", member="camera"))
    with pytest.raises(pytest.fail.Exception) as caught:
        settled(Error(faults))
    text = str(caught.value)
    assert "width accepts > 0, not -1" in text
    assert "scene holds no camera" in text


def test_raised_rethrows_exception_cause_and_falls_back_to_settled() -> None:
    """`raised` re-raises a `BaseException` cause directly and fails via `settled` when no exception cause exists."""
    cause = ValueError("broken frame")
    with pytest.raises(ValueError, match="broken frame") as caught:
        raised(Error(Fault.of(Reason.INVALID, "frame", cause)))
    assert caught.value is cause

    with pytest.raises(pytest.fail.Exception, match="frame is invalid"):
        raised(Error(Fault.of(Reason.INVALID, "frame", "not an exception")))


@pytest.mark.parametrize(
    "outcome, reason, subject, expected_count",
    [
        (Error(Fault.of(Reason.OUTSIDE, "width", -5, member="positive")), Reason.OUTSIDE, None, 1),
        (Error(Fault.of(Reason.OUTSIDE, "width", -5, member="positive")), Reason.OUTSIDE, "width", 1),
        (Error((*Fault.of(Reason.ABSENT, "a", member="x"), *Fault.of(Reason.INVALID, "b", "bad"))), Reason.INVALID, "b", 2),
        (Error(Fault.of(Reason.FAILED, "")), Reason.FAILED, "", 1),
    ],
    ids=["single-reason", "single-reason-and-subject", "multi-fault-match", "empty-subject-exact"],
)
def test_refused_returns_faults_for_matching_refusals(outcome: Outcome[object], reason: StrEnum, subject: str | None, expected_count: int) -> None:
    """`refused` accepts matching single or accumulated refusals and returns the full `Faults` tuple."""
    faults = refused(outcome, reason, subject=subject)
    assert len(faults) == expected_count
    assert any(fault.reason is reason and (subject is None or fault.subject == subject) for fault in faults)


@pytest.mark.parametrize(
    "outcome, reason, subject, fragments",
    [
        (Ok("present"), Reason.ABSENT, None, ("ABSENT", "present")),
        (Error(Fault.of(Reason.INVALID, "port", 0)), Reason.OUTSIDE, None, ("OUTSIDE", "INVALID", "port")),
        (Error(Fault.of(Reason.OUTSIDE, "height", -1, member="> 0")), Reason.OUTSIDE, "width", ("width", "height")),
        (Error(Fault.of(_DomainReason.SAME_TEXT, "job")), Reason.FAILED, None, ("Reason.FAILED", "_DomainReason.SAME_TEXT")),
    ],
    ids=["ok-outcome", "wrong-reason", "wrong-subject", "different-enum-same-text"],
)
def test_refused_fails_with_diagnostic_on_mismatch(outcome: Outcome[object], reason: StrEnum, subject: str | None, fragments: tuple[str, ...]) -> None:
    """`refused` rejects `Ok`, wrong reason, wrong subject, and distinct StrEnum sharing template text."""
    with pytest.raises(pytest.fail.Exception) as caught:
        refused(outcome, reason, subject=subject)
    message = str(caught.value)
    for fragment in fragments:
        assert fragment in message


def test_tcp_opens_for_a_test_requesting_the_event_loop_and_stays_refused_for_others(pytester: pytest.Pytester) -> None:
    """Under `--disable-socket` with warnings as errors, a test requesting `portal` creates a socket and a test requesting no fixture of the plugin is refused one."""
    pytester.makepyfile("""
        import socket

        import pytest


        def test_reaching(portal):
            socket.socket().close()


        def test_refused():
            with pytest.raises(UserWarning, match="tried to use socket"):
                socket.socket()
    """)
    pytester.runpytest_subprocess("--disable-plugin-autoload", "-p", "pytest_socket", "-p", "rasm_testing.hosting", "--disable-socket", "-W", "error").assert_outcomes(passed=2)


@pytest.mark.enable_socket
def test_hosted_captures_method_path_headers_and_body(hosted: Hosted) -> None:
    """`hosted` serves loopback HTTP, records lower-cased headers and full body, and returns the configured answer."""
    url, received = hosted(lambda request: Answer(status=201, headers={"X-Echo": request.headers["x-trace"]}, body=request.body.upper()))
    raw = _exchange(url, b"POST /jobs/submit HTTP/1.0\r\nHost: 127.0.0.1\r\nX-Trace: req-99\r\nContent-Length: 7\r\n\r\nframe-7")
    head, _, payload = raw.partition(b"\r\n\r\n")

    assert head.startswith(b"HTTP/1.1 201 ") or head.startswith(b"HTTP/1.0 201 ")
    assert b"x-echo: req-99" in head.lower()
    assert payload == b"FRAME-7"
    assert len(received) == 1
    assert isinstance(received[0], Received)
    assert (received[0].method, received[0].path, received[0].body) == ("POST", "/jobs/submit", b"frame-7")
    assert received[0].headers["x-trace"] == "req-99"


@pytest.mark.enable_socket
def test_hosted_answer_gate_blocks_response_until_event_releases(hosted: Hosted, portal: BlockingPortal) -> None:
    """An `Answer` with `gate` holds the response deterministically until `gate.set()` without wall-clock sleeps."""
    arrived = portal.call(anyio.Event)
    release = portal.call(anyio.Event)

    def respond(_request: Received) -> Answer:
        arrived.set()
        return Answer(status=202, body=b"released", gate=release)

    url, received = hosted(respond)
    future = portal.start_task_soon(anyio.to_thread.run_sync, _exchange, url, b"GET /gated HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n")
    portal.call(arrived.wait)
    assert len(received) == 1
    assert not future.done()

    portal.call(release.set)
    raw = future.result(timeout=5)
    head, _, payload = raw.partition(b"\r\n\r\n")
    assert head.startswith(b"HTTP/1.1 202 ") or head.startswith(b"HTTP/1.0 202 ")
    assert payload == b"released"


def test_hosted_shuts_down_cleanly_while_a_gated_request_is_in_flight(pytester: pytest.Pytester) -> None:
    """Server teardown cancels an unreleased `Answer.gate` immediately without hanging."""
    pytester.makepyfile("""
        import socket
        from urllib.parse import urlparse

        import anyio

        from rasm_testing.hosting import Answer


        def test_unreleased_gate_shutdown(hosted, portal):
            arrived = portal.call(anyio.Event)
            never = portal.call(anyio.Event)

            def hold(_request):
                arrived.set()
                return Answer(status=200, body=b"late", gate=never)

            url, _ = hosted(hold)
            parsed = urlparse(url)
            client = socket.create_connection((parsed.hostname, parsed.port), timeout=5.0)
            client.sendall(b"GET /stall HTTP/1.1\\r\\nHost: 127.0.0.1\\r\\nConnection: close\\r\\n\\r\\n")
            portal.call(arrived.wait)
            client.close()
    """)
    pytester.runpytest_subprocess("--disable-plugin-autoload", "-p", "pytest_socket", "-p", "rasm_testing.hosting", "--disable-socket").assert_outcomes(passed=1)
