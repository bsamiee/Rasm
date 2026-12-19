"""Commands for sourcing, building, verifying, approving, and publishing a declared font set."""

from enum import auto, StrEnum
from functools import partial
from pathlib import Path
from typing import Annotated

from cyclopts import Parameter
from expression import snd

from rasm.records.faults import accumulated, Outcome

from .builds import across, Builds, Report

# --- [TYPES] ----------------------------------------------------------------------------


class Action(StrEnum):
    """Stage applied to each selected face: write its UFO source, compile it when changed, verify its build, approve its shaping, or build and verify."""

    SOURCE = auto()
    BUILD = auto()
    CHECK = auto()
    APPROVE = auto()
    RUN = auto()


# --- [OPERATIONS] -----------------------------------------------------------------------


async def acted(builds: Builds, action: Action, /) -> Outcome[tuple[Report, ...]]:
    """Runs an action over the selected faces across worker processes."""
    match action:
        case Action.SOURCE:
            return accumulated(await across(builds.sourced, builds.selected))
        case Action.BUILD:
            return accumulated(outcome.map(snd) for outcome in await builds.settled(builds.selected))
        case Action.CHECK:
            return await builds.verified(await across(builds.staged, builds.selected))
        case Action.RUN:
            return await builds.verified(await builds.settled(builds.selected))
        case Action.APPROVE:
            return accumulated(await across(builds.approved, builds.selected))


async def performed(action: Action, declaration: Path, /, name: str | None = None, *, output: Path, cache: Annotated[Path, Parameter(parse=False)]) -> Outcome[tuple[Report, ...]]:
    """Runs an action across worker processes over each face a name selects in a set declaration, keeping every face's faults.

    Args:
        action: Stage to run.
        declaration: Set declaration TOML.
        name: Set, family, ornament set, typographic family, or PostScript name, `None` for the whole set.
        output: Folder the set's sources, binaries, and check reports write to.
        cache: Folder holding the pinned Unicode joining table, the tool's cache folder from the invocation.

    Builds key on the installed version of every distribution the app requires, transitively, each requirement taken where its marker holds for the extras requesting it.

    Returns:
        One report per face in declaration order, or every face's faults: `UNREADABLE` for a required distribution the environment lacks, `UNREADABLE` and `INVALID` for the declaration, corpus, or an approval,
        `OUTSIDE` for an original GSUB lookup kind or format the import holds no record for, `UNMET` for a build missing a requirement, `ABSENT` for an unknown name, a missing current build, a face a rule cannot measure, or
        an approval no requirement of the face reads, `FAILED` for failed hinting, a failed fontspector run or Unicode download, an outline operation the native boolean refuses,
        or feature code the compiler refuses, `UNWRITABLE` for an output.
    """
    return await Builds.opened(declaration, name, output=output, cache=cache).abind(lambda builds: acted(builds, action))


async def publish(declaration: Path, destination: Path, /, name: str | None = None, *, output: Path, cache: Annotated[Path, Parameter(parse=False)]) -> Outcome[tuple[Report, ...]]:
    """Publishes each face a name selects in a set declaration into a destination folder as TrueType and WOFF2, once every selected face's current build passes its check.

    Args:
        declaration: Set declaration TOML.
        destination: Folder the published files write to.
        name: Set, family, ornament set, typographic family, or PostScript name, `None` for the whole set.
        output: Folder the set's binaries and check reports live in.
        cache: Folder holding the pinned Unicode joining table, the tool's cache folder from the invocation.

    Returns:
        One report per face in declaration order, or the faults of staging, verification, or writing a published file.
    """
    return await Builds.opened(declaration, name, output=output, cache=cache).abind(lambda builds: builds.publication(destination))


# --- [COMMANDS] -------------------------------------------------------------------------

source = partial(performed, Action.SOURCE)
build = partial(performed, Action.BUILD)
check = partial(performed, Action.CHECK)
approve = partial(performed, Action.APPROVE)
run = partial(performed, Action.RUN)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Action", "approve", "build", "check", "performed", "publish", "run", "source"]
