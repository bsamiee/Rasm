"""Configure Hypothesis and load fixture plugins whose extras are available."""

from collections.abc import Iterator
from functools import partial
from importlib.metadata import distribution, EntryPoint, PackageNotFoundError
import sys

from hypothesis import settings
from hypothesis.configuration import set_hypothesis_home_dir, storage_directory
from packaging.requirements import Requirement
from packaging.utils import canonicalize_name
import pytest

# --- [OPERATIONS] -----------------------------------------------------------------------


def _load_optional_plugins(config: pytest.Config, /) -> None:
    try:
        dist = distribution(canonicalize_name(__name__.rpartition(".")[0]))
    except PackageNotFoundError:
        return
    manager = config.pluginmanager
    extras = frozenset(map(canonicalize_name, dist.metadata.get_all("Provides-Extra", ())))
    requirements = tuple((requirement, marker) for requirement in map(Requirement, dist.requires or ()) if (marker := requirement.marker) is not None and not marker.evaluate())

    def available(entry: EntryPoint, /) -> bool:
        extra = canonicalize_name(entry.module.rpartition(".")[2])
        if extra not in extras or any(map(manager.is_blocked, (entry.name, entry.module))) or any(map(manager.has_plugin, (entry.name, entry.module))):
            return False
        needed = tuple(requirement for requirement, marker in requirements if marker.evaluate({"extra": extra}))
        return bool(needed) and all(map(_installed, needed))

    for entry in filter(available, dist.entry_points.select(group="pytest11.optional")):
        if entry.module not in sys.modules:
            pytest.register_assert_rewrite(entry.module)
        plugin = entry.load()
        if not manager.is_registered(plugin):
            manager.register(plugin, entry.name)


def _installed(requirement: Requirement, /) -> bool:
    try:
        return requirement.specifier.contains(distribution(requirement.name).version, prereleases=True)
    except PackageNotFoundError:
        return False


# --- [COMPOSITION] ----------------------------------------------------------------------

pytest_plugins = (f"{__name__.rpartition('.')[0]}.hosting",)
settings.register_profile("default", settings.get_profile("default"), max_examples=40, deadline=None, database=None)
settings.register_profile("thorough", settings.get_profile("default"), max_examples=250)

# --- [ENTRY_POINTS] ---------------------------------------------------------------------


@pytest.hookimpl(wrapper=True)
def pytest_load_initial_conftests(early_config: pytest.Config) -> Iterator[None]:
    """Load optional plugins after explicit plugins and before final option parsing."""
    yield
    _load_optional_plugins(early_config)


def pytest_configure(config: pytest.Config) -> None:
    """Load fixtures for late registration and keep Hypothesis storage in pytest's cache."""
    _load_optional_plugins(config)
    if config.pluginmanager.has_plugin("cacheprovider"):
        previous = storage_directory(intent_to_write=False).home_directory
        config.add_cleanup(partial(set_hypothesis_home_dir, previous))
        set_hypothesis_home_dir(config.cache.mkdir("hypothesis"))
