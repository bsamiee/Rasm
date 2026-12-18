"""Configure Hypothesis and load fixture plugins whose extras are available."""

from collections.abc import Iterator
from functools import partial
from importlib.metadata import distributions
import sys

from hypothesis import settings
from hypothesis.configuration import set_hypothesis_home_dir, storage_directory
from packaging.requirements import Requirement
from packaging.utils import canonicalize_name
import pytest

# --- [CONSTANTS] ------------------------------------------------------------------------

_DISCOVERED = pytest.StashKey[None]()

# --- [OPERATIONS] -----------------------------------------------------------------------


def _installed(requirement: Requirement, /) -> bool:
    package = next(iter(distributions(name=requirement.name)), None)
    return package is not None and (not requirement.specifier or requirement.specifier.contains(package.version, prereleases=True))


def _load_optional_plugins(config: pytest.Config, /) -> None:
    if _DISCOVERED in config.stash:
        return
    config.stash[_DISCOVERED] = None

    distribution_name = __name__.rpartition(".")[0].replace(".", "-")
    dist = next(iter(distributions(name=distribution_name)), None)
    if dist is None:
        return

    manager = config.pluginmanager
    extras = frozenset(map(canonicalize_name, dist.metadata.get_all("Provides-Extra", ())))
    requirements = tuple(
        (requirement, marker)
        for requirement in map(Requirement, dist.requires or ())
        if (marker := requirement.marker) is not None and not marker.evaluate()
    )
    for entry in dist.entry_points.select(group="pytest11.optional"):
        module = entry.module
        extra = canonicalize_name(module.rpartition(".")[2])
        if extra not in extras or manager.is_blocked(entry.name) or manager.is_blocked(module) or manager.has_plugin(entry.name):
            continue
        needed = tuple(requirement for requirement, marker in requirements if marker.evaluate({"extra": extra}))
        if needed and all(map(_installed, needed)):
            if module not in sys.modules:
                pytest.register_assert_rewrite(module)
            if not manager.is_registered(plugin := entry.load()):
                manager.register(plugin, entry.name)


# --- [COMPOSITION] ----------------------------------------------------------------------

settings.register_profile("default", settings.get_profile("default"), max_examples=40, deadline=None, database=None)
settings.register_profile("thorough", settings.get_profile("default"), max_examples=250)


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
        set_hypothesis_home_dir(config.cache.mkdir("hypothesis"))
        config.add_cleanup(partial(set_hypothesis_home_dir, previous))
