"""Isolation and teardown of logging and telemetry state."""

import pytest

# --- [TESTS] ----------------------------------------------------------------------------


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
