"""The program's commands: each opens a set, takes its named families as far as it goes, and reports a face as soon as its family is done."""

from collections.abc import AsyncIterator, Awaitable, Callable
from pathlib import Path
from typing import Literal
lazy from functools import partial

lazy from anyio import amap, as_completed, to_process
lazy from expression import Error, Ok

from rasm.cli.folders import Folders
from rasm.foundry.builds import Report
from rasm.records.faults import Outcome
lazy from rasm.foundry.builds import Built, Project
lazy from rasm.foundry.declaration import Faces
lazy from rasm.records.faults import accumulated

# --- [OPERATIONS] -----------------------------------------------------------------------


def build(declaration: Path, /, *names: str, output: Path | None = None, folders: Folders) -> AsyncIterator[Outcome[Report]]:
    """Build every font whose drawings or proportions changed.

    Args:
        declaration: File declaring the set.
        names: Families or faces, the whole set without one.
        output: Folder of the set's sources, fonts and reports, in the program's cache folder when omitted.
        folders: Folders of the program.

    Returns:
        A report of each face, or its faults.
    """
    return _reported(Project.build, None, _opened(declaration, names, output, folders))


def check(declaration: Path, /, *names: str, output: Path | None = None, folders: Folders) -> AsyncIterator[Outcome[Report]]:
    """Build what changed and check it.

    Args:
        declaration: File declaring the set.
        names: Families or faces, the whole set without one.
        output: Folder of the set's sources, fonts and reports, in the program's cache folder when omitted.
        folders: Folders of the program.

    Returns:
        A report of each face that passes, or its faults.
    """
    return _reported(Project.check, "checked", _opened(declaration, names, output, folders))


def approve(declaration: Path, /, *names: str, output: Path | None = None, folders: Folders) -> AsyncIterator[Outcome[Report]]:
    """Build what changed and record its shaping as approved.

    Args:
        declaration: File declaring the set.
        names: Families or faces, the whole set without one.
        output: Folder of the set's sources, fonts and reports, in the program's cache folder when omitted.
        folders: Folders of the program.

    Returns:
        A report of each approved text face, or its faults.
    """
    return _reported(Project.approve, "approved", _opened(declaration, names, output, folders))


async def publish(declaration: Path, destination: Path, /, *names: str, output: Path | None = None, folders: Folders) -> Outcome[tuple[Report, ...]]:
    """Build and check, then write TrueType and WOFF2 files into a folder once every named face passes.

    Args:
        declaration: File declaring the set.
        destination: Folder the published files write to.
        names: Families or faces, the whole set without one.
        output: Folder of the set's sources, fonts and reports, in the program's cache folder when omitted.
        folders: Folders of the program.

    Returns:
        A report of each published face, or the faults of every one that misses a check.
    """

    async def released(project: Project, /) -> Outcome[tuple[Report, ...]]:
        async def written(families: tuple[tuple[Built, ...], ...], /) -> Outcome[tuple[Report, ...]]:
            faces = await amap(partial(to_process.run_sync, project.publish, destination), (done for family in families for done in family))
            return accumulated(faces).map(lambda held: tuple(done.reported("published") for done in held))

        return await accumulated(await amap(project.check, project.families)).abind(written)

    return await _opened(declaration, names, output, folders).abind(released)


def _opened(declaration: Path, names: tuple[str, ...], output: Path | None, folders: Folders, /) -> Outcome[Project]:
    return Project.opened(declaration, names, output=output or folders.cache / declaration.stem)


async def _reported(
    step: Callable[[Project, tuple[Faces, ...]], Awaitable[Outcome[tuple[Built, ...]]]], state: Literal["checked", "approved"] | None, opened: Outcome[Project], /
) -> AsyncIterator[Outcome[Report]]:
    """Runs a step on every family at once and yields each face's report when its family is done."""
    match opened:
        case Error(faults):
            yield Error(faults)
        case Ok(project):
            async with as_completed(*(step(project, family) for family in project.families)) as finished:
                async for family in finished:
                    for line in _lines(family.return_value, state):
                        yield line  # ruff: ignore[yield-in-context-manager-in-async-generator]


def _lines(family: Outcome[tuple[Built, ...]], state: Literal["checked", "approved"] | None, /) -> tuple[Outcome[Report], ...]:
    match family:
        case Error(faults):
            return (Error(faults),)
        case Ok(builds):
            return tuple(Ok(done.reported(state)) for done in builds)
