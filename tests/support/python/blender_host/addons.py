"""Live registration of an extension built on `rasm.addons`, for suites naming this module in `pytest_plugins`."""

from collections.abc import Callable, Iterator
from contextlib import ExitStack
from importlib import import_module

import pytest

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.telemetry import Telemetry
from rasm.addons.registration.declarations import Declaration, Registration
from rasm.blender_host.plugin import Extension
from rasm.testing.outcomes import settled

# --- [TYPES] ----------------------------------------------------------------------------

type Registered = Callable[[tuple[Declaration, ...]], Addon]

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="session")
def addon(extension: Extension) -> Iterator[Addon]:
    """Register the extension under test anew, and give the identity its declarations run under."""
    registration: Registration = import_module(extension.package).register.__self__
    registration.unregister()
    with registration.opened() as opened:
        yield settled(opened)


@pytest.fixture
def registered(extension: Extension) -> Iterator[Registered]:
    """Give a function that registers declarations under the extension until the case ends."""
    with ExitStack() as scope:
        yield lambda declarations: settled(scope.enter_context(Registration(extension.package, declarations, log=Telemetry).opened()))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Registered"]
