"""Isolation and teardown of logging and telemetry state."""

import pytest

# --- [TESTS] ----------------------------------------------------------------------------


def test_telemetry_isolates_every_case_and_restores_the_session(pytester: pytest.Pytester, monkeypatch: pytest.MonkeyPatch) -> None:
    """An extension registers its telemetry for the session. A case starts without any of it, one whose setup fails leaves nothing to the next, and the session's providers still refuse others at its end."""
    monkeypatch.setenv("OTEL_SERVICE_NAME", "inherited")
    monkeypatch.setenv("TRACEPARENT", "inherited-trace")
    monkeypatch.setenv("BAGGAGE", "tenant=inherited")
    pytester.makeconftest("""
        import logging
        import os

        from opentelemetry import baggage, context, logs, metrics, trace
        import opentelemetry.sdk.logs
        import opentelemetry.sdk.metrics
        import opentelemetry.sdk.trace
        import structlog
        from structlog.contextvars import bind_contextvars, get_contextvars

        SIGNALS = (
            (trace.get_tracer_provider, trace.set_tracer_provider, opentelemetry.sdk.trace.TracerProvider),
            (metrics.get_meter_provider, metrics.set_meter_provider, opentelemetry.sdk.metrics.MeterProvider),
            (logs.get_logger_provider, logs.set_logger_provider, opentelemetry.sdk.logs.LoggerProvider),
        )

        def install():
            for _, take, provider in SIGNALS:
                take(provider(shutdown_on_exit=False))

        def start(tenant):
            install()
            os.environ["OTEL_TENANT"] = tenant
            logging.getLogger().addHandler(logging.NullHandler())
            logging.getLogger().setLevel(logging.CRITICAL)
            structlog.configure(processors=[])
            bind_contextvars(tenant=tenant)
            context.attach(baggage.set_baggage("tenant", tenant))

        def state():
            variables = {name: value for name, value in os.environ.items() if name.startswith("OTEL_") or name in {"TRACEPARENT", "BAGGAGE"}}
            root = logging.getLogger()
            held = structlog.get_config() if structlog.is_configured() else None
            return [read() for read, _, _ in SIGNALS], variables, root.level, frozenset(root.handlers), held, get_contextvars(), baggage.get_all()

        def pytest_sessionstart(session):
            start("session")
            session.config.held = state()

        def pytest_sessionfinish(session):
            install()
            assert state() == session.config.held
    """)
    pytester.makepyfile("""
        import logging

        from conftest import SIGNALS, start, state
        import pytest

        @pytest.fixture
        def interrupted():
            start("case")
            raise RuntimeError("fixture setup interrupted")

        def isolated():
            providers, variables, _, _, *held = state()
            return not any(isinstance(provider, kind) for provider, (_, _, kind) in zip(providers, SIGNALS, strict=True)) and (variables, held) == ({}, [None, {}, {}])

        def test_interrupted(interrupted):
            pytest.fail("test body reached")

        def test_reads_none_of_it(caplog):
            assert isolated()
            logging.getLogger().critical("first record after a failed setup")
            assert "first record after a failed setup" in caplog.messages

        def test_quiet(quiet_telemetry):
            assert state()[1]["OTEL_TRACES_EXPORTER"] == "none"
    """)
    pytester.runpytest_subprocess("--disable-plugin-autoload", "-p", "rasm.testing.plugin", "-p", "no:randomly").assert_outcomes(passed=2, errors=1)
