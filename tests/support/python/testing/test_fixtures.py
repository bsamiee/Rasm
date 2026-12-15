"""Outcomes, fault assertions, and loopback HTTP hosting of `rasm.testing`."""

from enum import StrEnum
from functools import partial
from io import BytesIO
import socket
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


def _exchange(url: str, raw_request: bytes, /) -> bytes:
    """Sends one raw HTTP/1.0 request over TCP and reads until the server closes the connection."""
    parsed = urlparse(url)
    assert parsed.hostname is not None
    assert parsed.port is not None
    with socket.create_connection((parsed.hostname, parsed.port), timeout=5.0) as connection:
        connection.sendall(raw_request)
        return b"".join(iter(partial(connection.recv, 4096), b""))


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
    pytester.runpytest_subprocess("--disable-plugin-autoload", "-p", "pytest_socket", "-p", "rasm.testing.plugin", "--disable-socket", "-W", "error").assert_outcomes(passed=2)


@pytest.mark.enable_socket
def test_hosted_captures_method_path_headers_and_body(hosted: Hosted) -> None:
    """`hosted` serves loopback HTTP, records lower-cased headers and full body, and returns the configured answer."""
    url, received = hosted(lambda request: Answer(status=201, headers={"X-Echo": request.headers["x-trace"]}, body=request.body.upper()))
    raw = _exchange(url, b"POST /jobs/submit HTTP/1.0\r\nHost: 127.0.0.1\r\nX-Trace: req-99\r\nContent-Length: 7\r\n\r\nframe-7")
    head, _, payload = raw.partition(b"\r\n\r\n")

    assert head.startswith((b"HTTP/1.1 201 ", b"HTTP/1.0 201 "))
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
    assert head.startswith((b"HTTP/1.1 202 ", b"HTTP/1.0 202 "))
    assert payload == b"released"


def test_loopback_listeners_reach_tcp_and_hosted_servers_stop_with_a_gated_request_in_flight(pytester: pytest.Pytester) -> None:
    """A test requesting `loopback_socket` reaches TCP while one requesting no fixture of the plugin stays refused, and server teardown cancels an unreleased `Answer.gate` without hanging."""
    pytester.makepyfile(
        test_loopback="""
        import socket
        import pytest
        from pytest_socket import SocketBlockedError

        def test_bound(loopback_socket):
            assert loopback_socket.getsockname()[0] == "127.0.0.1"
            with socket.create_connection(loopback_socket.getsockname(), timeout=5) as client:
                connection, _ = loopback_socket.accept()
                with connection:
                    client.sendall(b"ping")
                    assert connection.recv(4) == b"ping"

        def test_other():
            with pytest.raises(SocketBlockedError):
                socket.socket()
    """,
        test_shutdown="""
        import socket
        from urllib.parse import urlparse

        import anyio

        from rasm.testing.hosting import Answer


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
    """,
    )
    pytester.runpytest_subprocess("--disable-plugin-autoload", "-p", "pytest_socket", "-p", "rasm.testing.plugin", "--disable-socket").assert_outcomes(passed=3)


def test_refused_cause_type_matches_same_fault_and_preserves_all_faults() -> None:
    """A cause requirement accepts subclasses and exception-type tuples only on the matching fault."""
    error = Error((*Fault.of(Reason.INVALID, "a", TypeError("x")), *Fault.of(Reason.FAILED, "", FileNotFoundError("y"))))
    assert refused(error, Reason.FAILED, subject="", cause=(ValueError, OSError)) == error.error
    with pytest.raises(pytest.fail.Exception, match="caused by"):
        refused(error, Reason.INVALID, cause=OSError)


@pytest.mark.parametrize("profile, examples", [("default", 40), ("thorough", 250)])
def test_hypothesis_profiles_are_selected_by_option(pytester: pytest.Pytester, profile: str, examples: int) -> None:
    """`--hypothesis-profile` selects each profile the base plugin registers before Hypothesis loads one, without a deadline."""
    pytester.makepyfile(f"""
        from hypothesis import settings

        def test_profile():
            assert settings.default.max_examples == {examples}
            assert settings.default.deadline is None
    """)
    pytester.runpytest_subprocess("--disable-plugin-autoload", "-p", "hypothesispytest", "-p", "rasm.testing.plugin", f"--hypothesis-profile={profile}").assert_outcomes(passed=1)


def test_base_plugin_does_not_require_optional_dependencies(pytester: pytest.Pytester) -> None:
    """An extra whose requirements name absent distributions registers no plugin and does not prevent collection."""
    pytester.makepyfile(
        absent="""
        from importlib import metadata

        present = metadata.distributions

        def distributions(**context):
            return iter(()) if context.get("name") in {"hypercorn", "opentelemetry-test-utils", "opencolorio"} else present(**context)

        metadata.distributions = distributions
    """
    )
    pytester.makepyfile("""
        def test_base(pytestconfig):
            manager = pytestconfig.pluginmanager
            assert not manager.hasplugin("rasm_hosting")
            assert not manager.hasplugin("rasm_telemetry")
            assert not manager.hasplugin("rasm_ocio")
    """)
    pytester.runpytest_subprocess("--disable-plugin-autoload", "-p", "absent", "-p", "rasm.testing.plugin").assert_outcomes(passed=1)


def test_telemetry_isolates_every_case_and_restores_the_session(pytester: pytest.Pytester, monkeypatch: pytest.MonkeyPatch) -> None:
    """Every case sees no inherited telemetry settings and cannot leak settings, logging, or providers into the next case or past the session."""
    monkeypatch.setenv("OTEL_SERVICE_NAME", "inherited")
    monkeypatch.setenv("TRACEPARENT", "inherited-trace")
    monkeypatch.setenv("BAGGAGE", "tenant=outer")
    pytester.makeconftest("""
        import logging
        import os

        import structlog
        from opentelemetry import trace
        from opentelemetry.sdk.trace import TracerProvider

        root = logging.getLogger()
        held = {}

        def state():
            return {name: value for name, value in os.environ.items() if name != "PYTEST_CURRENT_TEST"}, root.level, root.handlers.copy()

        def pytest_sessionstart(session):
            held["state"] = state()

        def pytest_sessionfinish(session):
            assert state() == held["state"]
            assert not structlog.is_configured()
            assert not isinstance(trace.get_tracer_provider(), TracerProvider)
    """)
    pytester.makepyfile("""
        import logging
        import os

        import structlog
        from opentelemetry import trace
        from opentelemetry.sdk.trace import TracerProvider

        def test_writes():
            assert not {"OTEL_SERVICE_NAME", "TRACEPARENT", "BAGGAGE"} & os.environ.keys()
            os.environ["OTEL_NEW"] = "inner"
            logging.getLogger().setLevel(logging.CRITICAL)
            logging.getLogger().addHandler(logging.NullHandler())
            structlog.configure(processors=[])
            trace.set_tracer_provider(TracerProvider())

        def test_reads_none_of_it(quiet_telemetry):
            assert "OTEL_NEW" not in os.environ
            assert os.environ["OTEL_TRACES_EXPORTER"] == "none"
            assert quiet_telemetry() is logging.getLogger().handlers
            assert logging.getLogger().level != logging.CRITICAL
            assert not structlog.is_configured()
            assert not isinstance(trace.get_tracer_provider(), TracerProvider)
    """)
    outcome = pytester.runpytest_subprocess("--disable-plugin-autoload", "-p", "rasm.testing.plugin")
    outcome.assert_outcomes(passed=2)
    assert outcome.ret == pytest.ExitCode.OK


@pytest.mark.parametrize("hosted", [False, True], ids=["headless", "blender"])
def test_ocio_config_selects_host_and_is_session_scoped(pytester: pytest.Pytester, *, hosted: bool) -> None:
    """The fixture reuses built-in or live-host configurations without requiring OCIO on the root interpreter."""
    pytester.makepyfile(
        PyOpenColorIO="""
        calls = []
        class Config:
            @staticmethod
            def CreateFromBuiltinConfig(name):
                calls.append(name)
                return object()

        def GetCurrentConfig():
            calls.append("live")
            return object()
    """
    )
    expected = "live" if hosted else "ocio://default"
    pytester.makepyfile(
        test_ocio=f"""
        import sys
        from types import ModuleType
        import PyOpenColorIO

        if {hosted!r}:
            sys.modules["bpy"] = ModuleType("bpy")

        def test_first(ocio_config):
            assert PyOpenColorIO.calls == [{expected!r}]

        def test_second(ocio_config):
            assert PyOpenColorIO.calls == [{expected!r}]
    """
    )
    pytester.runpytest_subprocess("--disable-plugin-autoload", "-p", "rasm.testing.plugin", "-p", "rasm_ocio").assert_outcomes(passed=2)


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


def test_benchmark_plugin_fails_skipped_measured_cases_and_modules(pytester: pytest.Pytester) -> None:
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
    outcome = pytester.runpytest_subprocess(
        "--disable-plugin-autoload", "-p", "pytest_benchmark.plugin", "-p", "rasm.testing.bench", "--benchmark-disable", "--continue-on-collection-errors", "-o", "python_files=bench_*.py"
    )
    outcome.assert_outcomes(failed=1, skipped=1, errors=1)
    outcome.stdout.fnmatch_lines_random(["*Measured case skipped: Skipped: absent input*", "*Measured module skipped: Skipped: could not import 'rasm_absent_module'*"])


def test_footprint_budget_uses_native_byte_delta(monkeypatch: pytest.MonkeyPatch) -> None:
    """The memory gate accepts equality but refuses an increase exceeding the byte threshold."""
    readings = iter((1000, 1100, 1000, 1101))
    monkeypatch.setattr(bench, "memory_footprint", lambda: next(readings))
    with bench.memory_footprint_budget(100):
        pass
    with pytest.raises(pytest.fail.Exception, match="101 bytes; budget 100 bytes"), bench.memory_footprint_budget(100):
        pass


def test_native_footprint_reads_live_process() -> None:
    """The footprint reader reports at least the interpreter's resident memory."""
    assert bench.memory_footprint() > 1_048_576


def test_digest_bytes_matches_blake2b_64_bit_vector() -> None:
    """The empty-input BLAKE2b-64 digest is independently specified by the algorithm."""
    assert bench.digest_bytes(b"") == "e4a6a0577479b2b4"


def test_array_digests_are_layout_independent_and_cover_shape_dtype_and_bytes() -> None:
    """Equal logical pixels have equal digests even in strided storage; distinct fields cannot collide by omission."""
    dense = numpy.arange(6, dtype=numpy.int16).reshape(2, 3)
    strided = numpy.zeros((2, 6), dtype=numpy.int16)
    strided[:, ::2] = dense
    assert digest_array(dense) == digest_array(strided[:, ::2])
    assert len({digest_array(dense), digest_array(dense.reshape(3, 2)), digest_array(dense.astype(numpy.uint16)), digest_array(dense + 1)}) == 4
    with pytest.raises(ValueError, match="nondeterministic pointer bytes"):
        digest_array(numpy.asarray(["pixel"], dtype=object))


def test_uniform_and_swatch_arrays_preserve_color_and_alpha() -> None:
    """RGBA premultiplication applies alpha to RGB alone; swatches are repeated across rows."""
    numpy.testing.assert_array_equal(uniform_rgba((0.5, 1.0, 2.0), alpha=0.25, shape=(1, 2), premultiply=True), [[[0.125, 0.25, 0.5, 0.25]] * 2])
    numpy.testing.assert_array_equal(swatch_row(((0.25, 0.5, 1.0), (1.0, 0.0, 0.5)), rows=2), [[[0.25, 0.5, 1.0], [1.0, 0.0, 0.5]]] * 2)


def test_hdr_grid_is_seeded_and_honors_layout_channel_and_subnormal_controls() -> None:
    """The grid shape never changes with storage layout, and seeded outputs are reproducible."""
    actual = synthetic_hdr_grid(16, 12, channels=4, seed=21, strided=True, denormal=True)
    assert actual.shape == (16, 12, 4)
    assert actual.dtype == numpy.float32
    assert not actual.flags.c_contiguous
    assert numpy.all((actual[:2, :1, :3] > 0) & (actual[:2, :1, :3] < numpy.finfo(numpy.float32).tiny))
    numpy.testing.assert_array_equal(actual, synthetic_hdr_grid(16, 12, channels=4, seed=21, strided=True, denormal=True))
    assert digest_array(actual) != digest_array(synthetic_hdr_grid(16, 12, channels=4, seed=22, strided=True, denormal=True))


def test_draw_ttf_has_requested_cmap_advance_bounds_and_name() -> None:
    """The font binary maps each glyph its Adobe Glyph List name reads and carries its metrics and family, readable by FontTools."""
    binary = draw_ttf({"A": (650, (((100, 0), (300, 700), (500, 0)),))}, family="Asymmetric", style="Bold")
    with TTFont(BytesIO(binary)) as font:
        assert font.getBestCmap() == {65: "A"}
        assert font["hmtx"]["A"] == (650, 100)
        assert font["glyf"]["A"].yMax == 700
        assert font["name"].getDebugName(1) == "Asymmetric"


def test_probe_font_keeps_required_letters_and_layout_features() -> None:
    """Requested script letters survive selection and lam-alef ligature is emitted in the binary."""
    data, joining, codes = probe_font(2, with_features=True, required=(0x0627, 0x0644))
    assert codes == (0x0627, 0x0644)
    assert joining[0x0627] == ("R", "ALEF")
    assert joining[0x0644] == ("D", "LAM")
    with TTFont(BytesIO(data)) as font:
        assert "uni0644_uni0627" in font.getGlyphOrder()
        assert {record.FeatureTag for record in font["GSUB"].table.FeatureList.FeatureRecord} == {"fina", "init", "medi", "rlig"}
