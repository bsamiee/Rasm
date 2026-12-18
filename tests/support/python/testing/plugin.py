"""Hypothesis profiles and storage, and the fixture plugin of each extra whose requirements are installed."""

from importlib.metadata import distributions, entry_points

from hypothesis import settings
from hypothesis.configuration import set_hypothesis_home_dir
from packaging.requirements import Requirement
import pytest

# --- [COMPOSITION] ----------------------------------------------------------------------

settings.register_profile("default", settings.get_profile("default"), max_examples=40, deadline=None, database=None)
settings.register_profile("thorough", settings.get_profile("default"), max_examples=250)

_DISTRIBUTION = next(filter(None, (entry.dist for entry in entry_points(group="pytest11", value=__name__))))
_NEEDS = frozenset(
    (extra, requirement.name)
    for requirement in map(Requirement, _DISTRIBUTION.requires or ())
    for extra in _DISTRIBUTION.metadata.get_all("Provides-Extra", [])
    if requirement.marker is not None and requirement.marker.evaluate({"extra": extra}) and not requirement.marker.evaluate()
)
pytest_plugins = tuple(
    entry.name
    for ready in ({extra for extra, _ in _NEEDS} - {extra for extra, name in _NEEDS if next(iter(distributions(name=name)), None) is None},)
    for entry in _DISTRIBUTION.entry_points.select(group="pytest11")
    if entry.module.rpartition(".")[2] in ready
)


def pytest_configure(config: pytest.Config) -> None:
    """Keeps Hypothesis storage in the pytest cache folder."""
    set_hypothesis_home_dir(config.cache.mkdir("hypothesis"))
