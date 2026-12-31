"""Configure Hypothesis and load the fixtures whose packages are installed."""

from functools import partial
from importlib.metadata import distribution, PackageNotFoundError

from expression.extra.result import catch
from hypothesis import settings
from hypothesis.configuration import set_hypothesis_home_dir, storage_directory
import pytest

# --- [COMPOSITION] ----------------------------------------------------------------------

pytest_plugins = tuple(
    f"{__name__.rpartition('.')[0]}.{module}"
    for module, package in (("hosting", None), ("bench", "pytest-benchmark"), ("ocio", "opencolorio"), ("telemetry", "opentelemetry-test-utils"))
    if package is None or catch(distribution, exception=PackageNotFoundError)(package).is_ok()
)

settings.register_profile("default", settings.get_profile("default"), max_examples=40, deadline=None, database=None)
settings.register_profile("thorough", settings.get_profile("default"), max_examples=250)

# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def pytest_configure(config: pytest.Config) -> None:
    """Keep Hypothesis storage in pytest's cache."""
    if config.pluginmanager.has_plugin("cacheprovider"):
        previous = storage_directory(intent_to_write=False).home_directory
        config.add_cleanup(partial(set_hypothesis_home_dir, previous))
        set_hypothesis_home_dir(config.cache.mkdir("hypothesis"))
