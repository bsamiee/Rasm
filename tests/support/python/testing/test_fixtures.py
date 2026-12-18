"""Outcomes, fault assertions, and loopback HTTP hosting of `rasm.testing`."""

from collections.abc import Callable
from contextlib import closing
from enum import StrEnum
import hashlib
from http import HTTPStatus
from http.client import HTTPConnection, HTTPMessage
from io import BytesIO
import os
from pathlib import Path
import select
import socket
import sys
from textwrap import dedent
from threading import Event
from urllib.parse import urlparse

import anyio
from anyio.from_thread import BlockingPortal
from expression import Error, Ok
from fontTools.ttLib import TTFont
import numpy
import pytest

from rasm.records import Fault, Outcome, Reason
from rasm.testing import bench, raised, refused, settled
from rasm.testing.arrays import digest_array, swatch_row, synthetic_hdr_grid, uniform_rgba
from rasm.testing.fonts import draw_ttf, probe_font
from rasm.testing.hosting import Answer, Hosted, Received

# --- [TYPES] ----------------------------------------------------------------------------


class _DomainReason(StrEnum):
    """Distinct reason enum sharing a template with `Reason.FAILED` to test identity matching."""

    SAME_TEXT = Reason.FAILED.value


# --- [OPERATIONS] -----------------------------------------------------------------------


def _exchange(url: str, sending: Callable[[HTTPConnection], None], /) -> tuple[int, HTTPMessage, bytes]:
    with closing(HTTPConnection(urlparse(url).netloc, timeout=5.0)) as connection:
        sending(connection)
        with connection.getresponse() as response:
            return response.status, response.headers, response.read()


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
    assert not (missing := tuple(fragment for fragment in fragments if fragment not in message)), missing


def test_hosted_captures_chunked_request_body_and_repeated_headers(hosted: Hosted) -> None:
    """Chunked bodies assemble completely and repeated field lines keep their order in both directions."""

    def submit(connection: HTTPConnection) -> None:
        connection.putrequest("POST", "/jobs%2Fsubmit?frame=7&frame=8&label=caf%C3%A9+noir")
        connection.putheader("X-Trace", "first")
        connection.putheader("x-trace", "café")
        connection.putheader("Transfer-Encoding", "chunked")
        connection.endheaders((b"fra", b"me-7"), encode_chunked=True)

    url, received = hosted(lambda request: Answer(status=HTTPStatus.CREATED, headers=tuple(("X-Echo", value) for name, value in request.header_items if name == "x-trace"), body=request.body.upper()))
    status, headers, payload = _exchange(url, submit)

    assert (status, headers.get_all("x-echo"), payload) == (HTTPStatus.CREATED, ["first", "café"], b"FRAME-7")
    (request,) = received
    assert (request.method, request.path, request.headers["x-trace"], request.body) == ("POST", "/jobs/submit", "café", b"frame-7")
    assert (request.raw_path, request.query_string) == (b"/jobs%2Fsubmit", b"frame=7&frame=8&label=caf%C3%A9+noir")


def test_hosted_omits_an_incomplete_request_after_disconnect(hosted: Hosted) -> None:
    """A truncated upload leaves no captured request and the server still handles another connection."""
    url, received = hosted(lambda request: Answer(body=request.path.encode()))
    endpoint = urlparse(url)
    assert endpoint.hostname is not None and endpoint.port is not None
    with socket.create_connection((endpoint.hostname, endpoint.port), timeout=5) as client, client.makefile("rb") as response:
        client.sendall(b"POST /partial HTTP/1.1\r\nHost: localhost\r\nContent-Length: 10\r\n\r\nfirst")
        client.shutdown(socket.SHUT_WR)
        response.read()

    status, _, payload = _exchange(url, lambda connection: connection.request("GET", "/complete"))
    assert (status, payload) == (HTTPStatus.OK, b"/complete")
    assert tuple(request.path for request in received) == ("/complete",)


def test_hosted_answer_gate_blocks_response_until_event_releases(hosted: Hosted, portal: BlockingPortal) -> None:
    """A gated response waits for release while the same server answers another request."""
    arrived = Event()
    release = portal.call(anyio.Event)

    def respond(request: Received) -> Answer:
        match request.path:
            case "/gated":
                arrived.set()
                return Answer(status=HTTPStatus.ACCEPTED, body=b"released", gate=release)
            case _:
                return Answer(body=b"independent")

    url, received = hosted(respond)
    with closing(HTTPConnection(urlparse(url).netloc, timeout=5)) as gated:
        gated.request("GET", "/gated")
        assert arrived.wait(5)
        status, _, payload = _exchange(url, lambda connection: connection.request("GET", "/independent"))
        assert (status, payload) == (HTTPStatus.OK, b"independent")
        assert tuple(request.path for request in received) == ("/gated", "/independent")
        assert gated.sock is not None
        assert not select.select((gated.sock,), (), (), 0)[0]

        portal.call(release.set)
        with gated.getresponse() as response:
            assert (response.status, response.read()) == (HTTPStatus.ACCEPTED, b"released")


def test_hosted_preserves_completed_request_when_peer_disconnects_before_gate_releases(hosted: Hosted, portal: BlockingPortal) -> None:
    """The peer reaches EOF with the gate closed, and its completed request stays in the capture."""
    arrived = Event()
    release = portal.call(anyio.Event)

    def respond(request: Received) -> Answer:
        arrived.set()
        return Answer(body=request.body, gate=release)

    url, received = hosted(respond)
    endpoint = urlparse(url)
    assert endpoint.hostname is not None and endpoint.port is not None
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
            with pytest.raises(SocketBlockedError):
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


def test_refused_cause_type_matches_same_fault_and_preserves_all_faults() -> None:
    """A cause requirement accepts subclasses and exception-type tuples only on the matching fault."""
    error = Error((*Fault.of(Reason.INVALID, "a", TypeError("x")), *Fault.of(Reason.FAILED, "", FileNotFoundError("y"))))
    assert refused(error, Reason.FAILED, subject="", cause=(ValueError, OSError)) == error.error
    with pytest.raises(pytest.fail.Exception, match="caused by"):
        refused(error, Reason.INVALID, cause=OSError)


@pytest.mark.parametrize(
    "profile, examples, cache_options",
    [
        pytest.param("default", 40, (), id="default-cache"),
        pytest.param("thorough", 250, (), id="thorough-cache"),
        pytest.param("thorough", 250, ("-p", "no:cacheprovider"), id="thorough-without-cache"),
    ],
)
def test_hypothesis_profiles_and_storage(pytester: pytest.Pytester, monkeypatch: pytest.MonkeyPatch, profile: str, examples: int, cache_options: tuple[str, ...]) -> None:
    """Hypothesis selects the requested profile and restores storage after pytest exits."""
    storage = pytester.path / "hypothesis-storage"
    monkeypatch.setenv("HYPOTHESIS_STORAGE_DIRECTORY", str(storage))
    pytester.makepyfile(f"""
        from hypothesis import settings
        from hypothesis.configuration import storage_directory

        def test_profile(pytestconfig):
            assert settings.get_current_profile_name() == {profile!r}
            assert settings.default.max_examples == {examples}
            assert settings.default.deadline is None
            assert settings.default.database is None
            cache = getattr(pytestconfig, "cache", None)
            expected = pytestconfig.rootpath / "hypothesis-storage" if cache is None else cache.mkdir("hypothesis")
            assert (cache is None) == {bool(cache_options)!r}
            assert storage_directory(intent_to_write=False).path == expected
    """)
    args = ["--disable-plugin-autoload", "-p", "hypothesispytest", "-p", "rasm.testing.plugin", f"--hypothesis-profile={profile}", *cache_options]
    run = pytester.runpython_c(
        dedent(f"""
        import pytest
        from hypothesis.configuration import storage_directory

        previous = storage_directory(intent_to_write=False).path
        exit_code = pytest.main({args!r})
        assert storage_directory(intent_to_write=False).path == previous
        raise SystemExit(exit_code)
    """)
    )
    assert run.ret == pytest.ExitCode.OK
    run.assert_outcomes(passed=1)


@pytest.mark.parametrize(
    "args, conftest_plugins, expected",
    [
        pytest.param(("--fixture-probe=yes",), (), "yes", id="autoload"),
        pytest.param(("--disable-plugin-autoload",), (), None, id="autoload-disabled"),
        pytest.param(("--disable-plugin-autoload", "-p", "rasm_testing", "--fixture-probe=yes"), (), "yes", id="base-entry-point"),
        pytest.param(("--disable-plugin-autoload", "-p", "rasm.testing.plugin", "-p", "available"), (), "default", id="explicit-module"),
        pytest.param(("--disable-plugin-autoload", "-p", "rasm_testing"), ("available",), "default", id="explicit-conftest-plugin"),
        pytest.param(("--disable-plugin-autoload",), ("rasm.testing.plugin",), "default", id="late-base-plugin"),
        pytest.param(("--disable-plugin-autoload", "-p", "rasm_testing", "-p", "no:available_fixture"), (), None, id="blocked-entry-point"),
        pytest.param(("--disable-plugin-autoload", "-p", "rasm_testing", "-p", "no:available"), (), None, id="blocked-module"),
    ],
)
def test_optional_plugins_respect_installed_requirements(
    pytester: pytest.Pytester, monkeypatch: pytest.MonkeyPatch, args: tuple[str, ...], conftest_plugins: tuple[str, ...], expected: str | None
) -> None:
    """Pytest loads eligible fixtures once and skips unavailable or blocked plugins."""
    monkeypatch.delenv("PYTEST_DISABLE_PLUGIN_AUTOLOAD", raising=False)
    monkeypatch.delenv("PYTEST_PLUGINS", raising=False)
    metadata = pytester.path / "rasm_testing-1.0.dist-info"
    metadata.mkdir()
    (metadata / "METADATA").write_text(
        """Metadata-Version: 2.4
Name: rasm-testing
Version: 1.0
Provides-Extra: available
Provides-Extra: absent
Provides-Extra: incompatible
Provides-Extra: gated
Requires-Dist: hypothesis>=6; extra == "available"
Requires-Dist: fixture-probe-missing; extra == "available" and python_version < "3"
Requires-Dist: fixture-probe-missing; extra == "absent"
Requires-Dist: hypothesis<1; extra == "incompatible"
Requires-Dist: hypothesis; extra == "gated" and python_version < "3"
""",
        encoding="utf-8",
    )
    (metadata / "entry_points.txt").write_text(
        """[pytest11]
rasm_testing = rasm.testing.plugin

[pytest11.optional]
available_fixture = available
absent_fixture = absent
incompatible_fixture = incompatible
gated_fixture = gated
""",
        encoding="utf-8",
    )
    if conftest_plugins:
        pytester.makeconftest(f"pytest_plugins = {conftest_plugins!r}")
    pytester.makepyfile(
        available="""
        import pytest

        def pytest_addoption(parser):
            parser.addoption("--fixture-probe", default="default")

        @pytest.fixture
        def available_probe(pytestconfig):
            return pytestconfig.getoption("--fixture-probe")
        """,
        test_optional=f"""
        import pytest

        def test_optional(request):
            expected = {expected!r}
            if expected is None:
                with pytest.raises(pytest.FixtureLookupError, match="available_probe"):
                    request.getfixturevalue("available_probe")
            else:
                assert request.getfixturevalue("available_probe") == expected
        """,
    )
    pytester.runpytest_subprocess(*args).assert_outcomes(passed=1)


def test_telemetry_isolates_every_case_and_restores_the_session(pytester: pytest.Pytester, monkeypatch: pytest.MonkeyPatch) -> None:
    """Failed fixture setup restores telemetry settings, logging, providers, and context before the next case."""
    monkeypatch.setenv("OTEL_SERVICE_NAME", "inherited")
    monkeypatch.setenv("TRACEPARENT", "inherited-trace")
    monkeypatch.setenv("BAGGAGE", "tenant=outer")
    pytester.makeconftest("""
        import logging
        import os

        from opentelemetry import baggage, context, logs, metrics, trace
        import opentelemetry.sdk.logs
        import opentelemetry.sdk.metrics
        import opentelemetry.sdk.trace
        import pytest
        import structlog
        from structlog.contextvars import bind_contextvars, get_contextvars

        root = logging.getLogger()
        held = {}
        signals = (
            (trace.get_tracer_provider, trace.set_tracer_provider, opentelemetry.sdk.trace.TracerProvider),
            (metrics.get_meter_provider, metrics.set_meter_provider, opentelemetry.sdk.metrics.MeterProvider),
            (logs.get_logger_provider, logs.set_logger_provider, opentelemetry.sdk.logs.LoggerProvider),
        )

        def state():
            return {name: value for name, value in os.environ.items() if name != "PYTEST_CURRENT_TEST"}, root.level, root.handlers.copy()

        @pytest.fixture
        def providers():
            return signals

        def pytest_sessionstart(session):
            held["state"] = state()
            held["providers"] = tuple(provider(shutdown_on_exit=False) for _, _, provider in signals)
            for (_, install, _), provider in zip(signals, held["providers"], strict=True):
                install(provider)
            structlog.configure(processors=[structlog.processors.JSONRenderer()])
            held["structlog"] = structlog.get_config()
            bind_contextvars(tenant="outer")
            held["span"] = held["providers"][0].get_tracer(__name__).start_span("session")
            held["context"] = context.attach(trace.set_span_in_context(held["span"], baggage.set_baggage("tenant", "outer")))

        def pytest_sessionfinish(session):
            try:
                assert state() == held["state"]
                assert structlog.is_configured()
                assert structlog.get_config() == held["structlog"]
                assert get_contextvars() == {"tenant": "outer"}
                assert baggage.get_all() == {"tenant": "outer"}
                assert trace.get_current_span() is held["span"]
                for (read, install, build), provider in zip(signals, held["providers"], strict=True):
                    assert read() is provider
                    replacement = build(shutdown_on_exit=False)
                    try:
                        install(replacement)
                        assert read() is provider
                    finally:
                        replacement.shutdown()
            finally:
                context.detach(held["context"])
                held["span"].end()
                for provider in held["providers"]:
                    provider.shutdown()
    """)
    pytester.makepyfile("""
        import logging
        import os

        from opentelemetry import baggage, context, trace
        import pytest
        import structlog
        from structlog.contextvars import bind_contextvars, get_contextvars

        @pytest.fixture
        def writes_then_raises(providers):
            assert not {"OTEL_SERVICE_NAME", "TRACEPARENT", "BAGGAGE"} & os.environ.keys()
            assert not structlog.is_configured()
            assert get_contextvars() == {}
            assert baggage.get_all() == {}
            assert not trace.get_current_span().get_span_context().is_valid
            os.environ["OTEL_NEW"] = "inner"
            logging.getLogger().setLevel(logging.CRITICAL)
            assert not logging.getLogger().isEnabledFor(logging.ERROR)
            logging.getLogger().addHandler(logging.NullHandler())
            structlog.configure(processors=[])
            bind_contextvars(tenant="inner", request="42")
            context.attach(baggage.set_baggage("tenant", "inner"))
            for read, install, provider in providers:
                assert not isinstance(read(), provider)
                inner = provider(shutdown_on_exit=False)
                try:
                    install(inner)
                    assert read() is inner
                finally:
                    inner.shutdown()
            raise RuntimeError("fixture setup interrupted")

        def test_failed_setup(writes_then_raises):
            pytest.fail("test body reached")

        @pytest.fixture
        def before_quiet():
            os.environ["OTEL_TRACES_EXPORTER"] = "earlier fixture"
            yield
            assert os.environ["OTEL_TRACES_EXPORTER"] == "earlier fixture"
            assert "OTEL_METRICS_EXPORTER" not in os.environ
            assert os.environ["OTEL_NEW"] == "independent write"

        def test_reads_none_of_it(providers, before_quiet, request, caplog):
            assert "OTEL_NEW" not in os.environ
            quiet_telemetry = request.getfixturevalue("quiet_telemetry")
            assert os.environ["OTEL_TRACES_EXPORTER"] == "none"
            root = logging.getLogger()
            assert quiet_telemetry() is root.handlers
            root.error("first record after failed setup")
            assert "first record after failed setup" in caplog.messages
            assert not structlog.is_configured()
            assert get_contextvars() == {}
            assert baggage.get_all() == {}
            assert not trace.get_current_span().get_span_context().is_valid
            for read, _, provider in providers:
                assert not isinstance(read(), provider)
            os.environ["OTEL_NEW"] = "independent write"
    """)
    outcome = pytester.runpytest_subprocess("--disable-plugin-autoload", "-p", "rasm.testing.plugin")
    outcome.assert_outcomes(passed=1, errors=1)
    outcome.stdout.fnmatch_lines(["*RuntimeError: fixture setup interrupted"])
    assert outcome.ret == pytest.ExitCode.TESTS_FAILED


@pytest.mark.parametrize("hosted", [False, True], ids=["standalone", "blender"])
def test_ocio_config_selects_host_and_is_session_scoped(pytester: pytest.Pytester, *, hosted: bool) -> None:
    """Each session captures its selected config once and owns its mutations."""
    pytester.makepyfile(
        PyOpenColorIO="""
        from dataclasses import dataclass

        loads = []

        @dataclass
        class Config:
            name: str

            @staticmethod
            def CreateFromBuiltinConfig(name):
                loaded = Config(name)
                loads.append(loaded)
                return loaded

        live_config = Config("Blender active config")

        def GetCurrentConfig():
            loads.append(live_config)
            return live_config
    """
    )
    expected = "Blender active config" if hosted else "ocio://default"
    pytester.makepyfile(
        test_ocio=f"""
        import sys
        from types import ModuleType
        import PyOpenColorIO

        sys.modules["bpy"] = ModuleType("bpy") if {hosted!r} else None

        def test_config_source(ocio_config):
            assert ocio_config.name == {expected!r}
            assert len(PyOpenColorIO.loads) == 1

        def test_config_edits_stay_local(ocio_config, monkeypatch):
            monkeypatch.setattr(ocio_config, "name", "session edit")
            assert PyOpenColorIO.live_config.name == "Blender active config"
            assert len(PyOpenColorIO.loads) == 1
    """
    )
    pytester.runpytest_subprocess("--disable-plugin-autoload", "-p", "rasm.testing.plugin", "-p", "rasm.testing.ocio").assert_outcomes(passed=2)


def test_benchmark_plugin_collects_garbage_around_cases_and_smoke_runs_each_workload_once(pytester: pytest.Pytester) -> None:
    """With automatic GC disabled, the plugin collects before a measured case sets up and after it tears down, and a smoke run exercises each oracle without replaying a single-use workload."""
    pytester.makeconftest("""
        import gc
        import pytest
        import weakref

        class Cycle:
            def __init__(self):
                self.self = self

        gc.disable()
        before = weakref.ref(Cycle())
        after = None

        @pytest.fixture
        def cyclic():
            global after
            assert before() is None
            after = weakref.ref(Cycle())
            return after

        def pytest_sessionfinish(session):
            assert after() is None
    """)
    pytester.makepyfile("""
        from rasm.testing.bench import allocated, counted, traced, written

        def records():
            yield b"payload"
            raise AssertionError("replayed the workload")

        def test_cycle(cyclic, benchmark):
            assert benchmark(cyclic) is not None

        def test_consumed(benchmark):
            consume = records().__next__
            assert benchmark(consume) == b"payload"
            benchmark.extra_info |= {**counted(consume, calls=2), **written(consume, calls=2), **traced(consume), **allocated(consume, calls=2)}
    """)
    outcome = pytester.runpytest_subprocess("--disable-plugin-autoload", "-p", "pytest_benchmark.plugin", "-p", "rasm.testing.bench", "--benchmark-disable")
    outcome.assert_outcomes(passed=2)
    assert outcome.ret == pytest.ExitCode.OK


@pytest.mark.parametrize("mode", [(), ("--benchmark-disable",)], ids=["timed", "smoke"])
def test_benchmark_plugin_fails_skipped_measured_cases_and_modules(pytester: pytest.Pytester, mode: tuple[str, ...]) -> None:
    """A measured session fails a skipped benchmark case and a module skipped at import, and keeps a skipped case that measures nothing."""
    pytester.makepyfile(
        bench_skipped="""
        import pytest

        pytest.importorskip("rasm_absent_module")
    """,
        bench_cases="""
        import pytest

        def test_skipped(benchmark):
            pytest.skip("absent input")

        def test_unmeasured():
            pytest.skip("not a benchmark")
    """,
    )
    arguments = ("--disable-plugin-autoload", "-p", "pytest_benchmark.plugin", "-p", "rasm.testing.bench", "--continue-on-collection-errors", "-o", "python_files=bench_*.py")
    outcome = pytester.runpytest_subprocess(*arguments, *mode)
    outcome.assert_outcomes(failed=1, skipped=1, errors=1)
    outcome.stdout.fnmatch_lines_random(["*Measured case skipped: Skipped: absent input*", "*Measured module skipped: Skipped: could not import 'rasm_absent_module'*"])


def test_benchmark_plugin_reports_cases_missing_from_a_direct_timed_run(pytester: pytest.Pytester) -> None:
    """An enabled run fails when a benchmark skips or never records timing, even without export flags."""
    pytester.makepyfile("""
        import pytest

        def test_skipped(benchmark):
            pytest.skip("absent input")

        def test_omitted(benchmark):
            benchmark.extra_info["digest"] = "case without timing"

        def test_timed(benchmark):
            assert benchmark.pedantic(lambda: 17, rounds=2) == 17

        def test_unmeasured():
            pytest.skip("not a benchmark")
    """)
    plugins = ("--disable-plugin-autoload", "-p", "pytest_benchmark.plugin", "-p", "rasm.testing.bench")
    outcome = pytester.runpytest_subprocess(*plugins)
    outcome.assert_outcomes(passed=1, failed=2, skipped=1)
    outcome.stdout.fnmatch_lines_random(["*Measured case skipped: Skipped: absent input*", "*Benchmark case recorded no timing samples*"])
    pytester.runpytest_subprocess(*plugins, "--benchmark-skip").assert_outcomes(skipped=4)


def test_benchmark_counter_unavailability_does_not_run_the_workload(monkeypatch: pytest.MonkeyPatch) -> None:
    """A missing counter sample disables its pass before a workload can write or consume input."""
    monkeypatch.setattr(bench, "darwin_counters", lambda: None)

    def invoked() -> None:
        pytest.fail("the unavailable counter pass replayed the workload")

    assert bench.counted(invoked, calls=2) == {}


@pytest.mark.skipif(sys.platform == "win32", reason="Memray requires POSIX")
def test_benchmark_allocation_pass_defers_to_pytest_memray(pytester: pytest.Pytester) -> None:
    """A case with a Memray budget leaves the active tracker in control."""
    pytester.makepyfile("""
        import pytest
        from rasm.testing.bench import allocated

        @pytest.mark.limit_memory("1 MB")
        def test_profiled(benchmark):
            assert benchmark.pedantic(lambda: 17, rounds=2) == 17
            assert allocated(lambda: pytest.fail("the allocation pass replayed the workload"), calls=1) == {}

        def test_unprofiled(benchmark):
            assert benchmark.pedantic(lambda: 29, rounds=2) == 29
            assert allocated(lambda: bytearray(1024), calls=16)["alloc_count"] > 0
    """)
    pytester.runpytest_subprocess("--disable-plugin-autoload", "-p", "pytest_benchmark.plugin", "-p", "rasm.testing.bench").assert_outcomes(passed=2)


def test_benchmark_heap_pass_owns_its_trace(pytester: pytest.Pytester) -> None:
    """A transient allocation contributes to the peak, and an existing trace keeps its own peak."""
    pytester.makepyfile("""
        import tracemalloc

        import pytest
        from rasm.testing.bench import traced

        def test_peak():
            size = 2 ** 20
            metrics = traced(lambda: bytearray(size))
            assert size <= metrics["peak_bytes"] < 2 * size
            assert not tracemalloc.is_tracing()

        def test_existing_trace():
            tracemalloc.start()
            try:
                bytearray(2 ** 20)
                before = tracemalloc.get_traced_memory()[1]
                with pytest.raises(RuntimeError, match="already active"):
                    traced(lambda: pytest.fail("the workload ran under the caller's trace"))
                assert tracemalloc.get_traced_memory()[1] >= before
            finally:
                tracemalloc.stop()
    """)
    pytester.runpytest_subprocess("--disable-plugin-autoload").assert_outcomes(passed=2)


def test_benchmark_child_pass_reports_the_childs_final_diagnostic() -> None:
    """A subprocess can fail after a large stderr write and still report its final diagnostic."""
    script = "import sys; sys.stderr.write('context\\n' * 100_000); sys.exit('missing prerequisite')"
    with pytest.raises(pytest.fail.Exception, match="(?s)exited 1.*missing prerequisite"):
        bench.waited((sys.executable, "-c", script))


@pytest.mark.skipif(sys.platform == "win32", reason="wait4 and executable lookup via the supplied PATH require POSIX")
def test_benchmark_child_pass_measures_executable_from_supplied_path(tmp_path: Path) -> None:
    """Child measurement searches the supplied PATH and reports peak resident bytes."""
    executable = tmp_path / "measured-python"
    executable.symlink_to(sys.executable)
    assert bench.waited((executable.name, "-c", "raise SystemExit(0)"), env={"PATH": str(tmp_path)})["resident_peak_bytes"] > 0


@pytest.mark.skipif(sys.platform == "win32", reason="wait4 requires POSIX")
def test_benchmark_child_pass_reaps_interrupted_child(monkeypatch: pytest.MonkeyPatch) -> None:
    """Interrupting the wait reaps the spawned child before propagating the interruption."""
    children: list[int] = []

    def interrupted(pid: int, _options: int) -> None:
        children.append(pid)
        raise KeyboardInterrupt

    monkeypatch.setattr(os, "wait4", interrupted)
    with pytest.raises(KeyboardInterrupt):
        bench.waited((sys.executable, "-c", ""))
    (child,) = children
    with pytest.raises(ChildProcessError):
        os.waitpid(child, 0)


def test_footprint_budget_uses_native_byte_delta(monkeypatch: pytest.MonkeyPatch) -> None:
    """The memory gate accepts equality but refuses an increase exceeding the byte threshold."""
    readings = iter((1000, 1100, 1000, 1101))
    monkeypatch.setattr(bench, "memory_footprint", lambda: next(readings))
    with bench.memory_footprint_budget(100):
        pass
    with pytest.raises(pytest.fail.Exception, match="101 bytes; budget 100 bytes"), bench.memory_footprint_budget(100):
        pass


def test_digest_bytes_matches_blake2b_64_bit_vector() -> None:
    """The empty-input BLAKE2b-64 digest is independently specified by the algorithm."""
    assert bench.digest_bytes(b"") == "e4a6a0577479b2b4"


def test_array_digests_are_layout_independent_and_cover_shape_dtype_and_bytes() -> None:
    """Equal logical pixels have equal digests even in strided storage; distinct fields cannot collide by omission."""
    rows, columns = 257, 263
    dense = numpy.arange(rows * columns, dtype=">i4").reshape(rows, columns)
    strided = numpy.zeros((rows, 2 * columns), dtype=dense.dtype)
    strided[:, ::2] = dense
    reversed_pixels = dense[::-1, ::-1]
    broadcast = numpy.broadcast_to(dense[:, :1], dense.shape)
    changed = dense.copy()
    changed[-1, -1] += 1
    digest = digest_array(dense)
    assert digest == hashlib.blake2b(f"{dense.shape}:{dense.dtype}".encode() + dense.tobytes(), digest_size=8).hexdigest()
    assert digest_array(strided[:, ::2]) == digest
    assert digest_array(numpy.asfortranarray(dense)) == digest
    assert digest_array(reversed_pixels) == digest_array(reversed_pixels.copy()) != digest
    assert digest_array(broadcast) == digest_array(broadcast.copy()) != digest
    assert digest != digest_array(dense.reshape(columns, rows))
    assert digest != digest_array(dense.view(">u4"))
    assert digest != digest_array(changed)
    with pytest.raises(ValueError, match="nondeterministic pointer bytes"):
        digest_array(numpy.asarray(["pixel"], dtype=object))
    with pytest.raises(ValueError, match="Variable-width strings"):
        digest_array(numpy.asarray(["pixel"], dtype=numpy.dtypes.StringDType()))


def test_array_digest_covers_fixed_width_records_without_repacking() -> None:
    """A strided record contributes its complete element bytes in logical order."""
    layout = numpy.dtype({"names": ["luminance"], "formats": [">u2"], "offsets": [1], "itemsize": 4})
    records = numpy.frombuffer(bytes(range(20)), dtype=layout)[::-2]
    expected_bytes = bytes(range(16, 20)) + bytes(range(8, 12)) + bytes(range(4))
    assert digest_array(records) == hashlib.blake2b(f"{records.shape}:{layout}".encode() + expected_bytes, digest_size=8).hexdigest()


def test_uniform_and_swatch_arrays_preserve_color_and_alpha() -> None:
    """RGBA premultiplication applies alpha to RGB alone; swatches are repeated across rows."""
    numpy.testing.assert_array_equal(uniform_rgba((0.5, 1.0, 2.0), alpha=0.25, shape=(1, 2), premultiply=True), [[[0.125, 0.25, 0.5, 0.25]] * 2])
    swatches = swatch_row(((0.25, 0.5, 1.0), (1.0, 0.0, 0.5)), rows=2)
    numpy.testing.assert_array_equal(swatches, [[[0.25, 0.5, 1.0], [1.0, 0.0, 0.5]]] * 2)
    swatches[0, 0] = 0.0
    numpy.testing.assert_array_equal(swatches[1, 0], (0.25, 0.5, 1.0))


def test_hdr_grid_is_seeded_and_honors_layout_channel_and_subnormal_controls() -> None:
    """Layout selects storage independently of radiance, coverage and numeric stress."""
    height, width = 17, 13
    actual = synthetic_hdr_grid(height, width, channels=4, seed=21, edge_alpha=0.25, strided=True, denormal=True)
    dense = synthetic_hdr_grid(height, width, channels=4, seed=21, edge_alpha=0.25, denormal=True)
    ordinary = synthetic_hdr_grid(height, width, channels=4, seed=21, edge_alpha=0.25)
    assert actual.shape == (height, width, 4)
    assert actual.dtype == numpy.float32
    assert dense.flags.c_contiguous
    assert not actual.flags.c_contiguous
    shadow = actual[:2, :1, :3].view(numpy.uint32)
    assert numpy.all((0 < shadow) & (shadow < 1 << 23))
    assert actual[0, 0, 3] == 0.25
    assert actual[8, 6, 3] == 1.0
    numpy.testing.assert_array_equal(actual.view(numpy.uint32), dense.view(numpy.uint32))
    numpy.testing.assert_array_equal(actual[4:8, 3:6, :3], ordinary[4:8, 3:6, :3] * numpy.float32(6.5))
    numpy.testing.assert_array_equal(actual[..., 3], ordinary[..., 3])
    numpy.testing.assert_array_equal(actual[..., :3].view(numpy.uint32), synthetic_hdr_grid(height, width, seed=21, denormal=True).view(numpy.uint32))
    reseeded = synthetic_hdr_grid(height, width, channels=4, seed=22, edge_alpha=0.25, strided=True, denormal=True)
    numpy.testing.assert_array_equal(actual[..., 3], reseeded[..., 3])
    numpy.testing.assert_array_equal(actual[..., :2], reseeded[..., :2])
    assert not numpy.array_equal(actual[..., 2], reseeded[..., 2])


def test_draw_ttf_serializes_outline_metrics_and_face_identity() -> None:
    binary = draw_ttf({"A": (650, (((100, -40), (300, 700), (500, 0)),))}, family="Asymmetric Test", style="Bold", ascent=780, descent=-230)
    with TTFont(BytesIO(binary), checkChecksums=2) as font:
        font.ensureDecompiled()
        assert font.getBestCmap() == {65: "A"}
        assert font.getGlyphOrder() == [".notdef", "A"]
        assert tuple(font["glyf"]["A"].coordinates) == ((100, -40), (300, 700), (500, 0))
        assert font["hmtx"]["A"] == (650, 100)
        assert (font["head"].xMin, font["head"].yMin, font["head"].xMax, font["head"].yMax) == (100, -40, 500, 700)
        assert (font["hhea"].ascent, font["hhea"].descent) == (780, -230)
        os2 = font["OS/2"]
        assert (os2.sTypoAscender, os2.sTypoDescender, os2.usWinAscent, os2.usWinDescent) == (780, -230, 780, 230)
        assert (os2.usWeightClass, os2.fsSelection, font["head"].macStyle) == (700, 0b100000, 0b1)
        assert tuple(map(font["name"].getDebugName, (1, 2, 4, 6))) == ("Asymmetric Test", "Bold", "Asymmetric Test Bold", "AsymmetricTest-Bold")


def test_draw_ttf_preserves_explicit_cmap_and_variation_sequences() -> None:
    glyphs = dict.fromkeys(("A", "u1F441", "eye.text", "eye.emoji"), (400, ((40, 0, 360, 420),)))
    cmap = {0x1F441: "u1F441", 0xE000: "eye.text"}
    variations = {(0x1F441, 0xFE0E): None, (0x1F441, 0xFE0F): "eye.emoji"}
    binary = draw_ttf(glyphs, cmap=cmap, variations=variations)
    assert binary == draw_ttf(glyphs, cmap=dict(reversed(cmap.items())), variations=dict(reversed(variations.items())))
    with TTFont(BytesIO(binary)) as font:
        assert font.getBestCmap() == cmap
        subtables = {(table.platformID, table.platEncID): table for table in font["cmap"].tables}
        assert subtables[3, 1].cmap == {0xE000: "eye.text"}
        assert subtables[0, 5].format == 14
        assert subtables[0, 5].uvsDict == {0xFE0E: [(0x1F441, None)], 0xFE0F: [(0x1F441, "eye.emoji")]}
    with TTFont(BytesIO(draw_ttf(glyphs, cmap={}))) as font:
        assert font.getBestCmap() == {}


@pytest.mark.parametrize(("code", "glyph", "message"), [(-1, "A", "Unicode scalar"), (0xD800, "A", "Unicode scalar"), (0x110000, "A", "Unicode scalar"), (0x41, "glyph1", "missing glyph")])
def test_draw_ttf_refuses_invalid_cmap_rows(code: int, glyph: str, message: str) -> None:
    with pytest.raises(ValueError, match=message):
        draw_ttf({"A": (400, ())}, cmap={code: glyph})


@pytest.mark.parametrize(("base", "selector", "target", "message"), [(0x41, 0x42, "A", "variation selectors"), (0x42, 0xFE0F, None, "require cmap entries"), (0x41, 0xFE0F, "glyph1", "missing glyph")])
def test_draw_ttf_refuses_invalid_variation_sequences(base: int, selector: int, target: str | None, message: str) -> None:
    with pytest.raises(ValueError, match=message):
        draw_ttf({"A": (400, ())}, variations={(base, selector): target})


def test_draw_ttf_registers_position_substitutions_for_the_declared_script() -> None:
    glyphs = dict.fromkeys(("uni0628", "uni0628.alt", "uni0628.alt.init"), (400, ()))
    features = "# Arabic default\nlanguagesystem arab dflt;\nfeature salt { sub uni0628 by uni0628.alt; } salt;"
    with TTFont(BytesIO(draw_ttf(glyphs, features=features))) as font:
        table = font["GSUB"].table
        (arabic,) = table.ScriptList.ScriptRecord
        assert arabic.ScriptTag == "arab"
        registered = {table.FeatureList.FeatureRecord[index].FeatureTag: table.FeatureList.FeatureRecord[index].Feature for index in arabic.Script.DefaultLangSys.FeatureIndex}
        assert set(registered) == {"init", "salt"}
        (lookup,) = registered["init"].LookupListIndex
        assert table.LookupList.Lookup[lookup].SubTable[0].mapping == {"uni0628.alt": "uni0628.alt.init"}


def test_probe_font_keeps_required_letters_and_layout_features() -> None:
    """Required script letters map through cmap and the ligature substitutes their ordered glyphs."""
    data, joining, codes = probe_font(1, with_features=True, required=iter((0x0644, 0x0627, 0x0644)))
    assert codes == (0x0627, 0x0644)
    assert joining[0x0627] == ("R", "ALEF")
    assert joining[0x0644] == ("D", "LAM")
    with TTFont(BytesIO(data)) as font:
        cmap = font.getBestCmap()
        assert cmap is not None
        assert (cmap[0x0627], cmap[0x0644]) == ("uni0627", "uni0644")
        substitutions = font["GSUB"].table
        (arabic,) = substitutions.ScriptList.ScriptRecord
        assert arabic.ScriptTag == "arab"
        features = {record.FeatureTag: record.Feature for index in arabic.Script.DefaultLangSys.FeatureIndex for record in (substitutions.FeatureList.FeatureRecord[index],)}
        assert set(features) == {"fina", "init", "medi", "rlig"}
        ligatures = {
            (lead, *ligature.Component): ligature.LigGlyph
            for index in features["rlig"].LookupListIndex
            for subtable in substitutions.LookupList.Lookup[index].SubTable
            for lead, rules in subtable.ligatures.items()
            for ligature in rules
        }
        assert ligatures == dict.fromkeys((("uni0644", "uni0627"), ("uni0644.init", "uni0627.fina"), ("uni0644.medi", "uni0627.fina")), "uni0644_uni0627")


def test_probe_font_with_features_disabled_keeps_only_nominal_glyphs() -> None:
    binary, joining, codes = probe_font(0, with_features=False, required=(0x0627, 0x0644))
    assert codes == (0x0627, 0x0644)
    assert set(joining) == {0x0627, 0x0640, 0x0644}
    with TTFont(BytesIO(binary)) as font:
        assert "GSUB" not in font
        assert font.getGlyphOrder() == [".notdef", "space", "x", "H", "uni0640", "uni0627", "uni0644", "uni064E", "uni064F", "uni0650", "uni0651", "uni0653"]


def test_probe_font_refuses_required_codepoints_outside_its_repertoire() -> None:
    with pytest.raises(ValueError, match=r"U\+0061, U\+062B"):
        probe_font(22, with_features=False, required=(0x062B, 0x61))
    with pytest.raises(ValueError, match="Unicode scalar"):
        probe_font(0, with_features=False, required=(0xD800,))
    with pytest.raises(ValueError, match="Letter count"):
        probe_font(-1, with_features=False)
