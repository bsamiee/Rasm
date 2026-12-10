"""Hypothesis policy and dependency-gated pytest fixture registration."""

from importlib.util import find_spec
import os

from hypothesis import settings
import pytest

# --- [OPERATIONS] -----------------------------------------------------------------------


def _available(module: str, /) -> bool:
    try:
        return find_spec(module) is not None
    except ModuleNotFoundError:
        return False


# --- [COMPOSITION] ----------------------------------------------------------------------


def pytest_configure(config: pytest.Config) -> None:
    """Configures property testing and loads optional fixtures when their dependencies are installed."""
    for profile, count in (("default", 40), ("ci", 100), ("thorough", 250)):
        settings.register_profile(profile, max_examples=count, deadline=None)
    settings.load_profile(os.environ.get("HYPOTHESIS_PROFILE", "default"))

    manager = config.pluginmanager
    for name, module, dependencies in (
        ("rasm_hosting", "rasm.testing.hosting", ("hypercorn", "anyio", "msgspec", "pytest_socket")),
        ("rasm_telemetry", "rasm.testing.telemetry", ("opentelemetry.test.globals_test", "structlog")),
        ("rasm_ocio", "rasm.testing.ocio", ("PyOpenColorIO",)),
    ):
        if not manager.hasplugin(name) and not manager.is_blocked(name) and all(map(_available, dependencies)):
            manager.import_plugin(module)
