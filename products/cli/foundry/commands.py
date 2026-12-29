"""The program's commands: each opens a set, takes its named families as far as it goes, and reports a face as soon as its family is done."""

from collections.abc import AsyncIterator, Awaitable, Callable
from functools import partial
from pathlib import Path
from typing import Literal

lazy from anyio import amap, as_completed, to_process
lazy from expression import Error, Ok

from rasm.cli.folders import Folders
from rasm.foundry.builds import Project, Report
from rasm.records.faults import Outcome
lazy from rasm.foundry.builds import Built
lazy from rasm.foundry.declaration import Faces
lazy from rasm.records.faults import accumulated

# --- [OPERATIONS] -----------------------------------------------------------------------


async def publish(declaration: Path, destination: Path, /, *names: str, output: Path | None = None, folders: Folders) -> Outcome[tuple[Report, ...]]:
    """Build and check, then write TrueType and WOFF2 files into a folder once every named face passes.

    Args:
        declaration: File declaring the set.
        destination: Folder the published files write to.
        names: Families or faces, the whole set without one.
        output: Folder of the set's sources, fonts and findings, in the program's cache folder when omitted.
        folders: Folders of the program.

    Returns:
        A report of each published face, or the faults of every one that misses a check.
    """

    async def released(project: Project, /) -> Outcome[tuple[Report, ...]]:
        async def written(families: tuple[tuple[Built, ...], ...], /) -> Outcome[tuple[Report, ...]]:
            faces = await amap(partial(to_process.run_sync, project.publish, destination), (*family for family in families))
            return accumulated(faces).map(lambda held: tuple(done.reported("published") for done in held))

        return await accumulated(await amap(project.check, project.families)).abind(written)

    return await _opened(declaration, names, output, folders).abind(released)


def _opened(declaration: Path, names: tuple[str, ...], output: Path | None, folders: Folders, /) -> Outcome[Project]:
    return Project.opened(declaration, names, output=output or folders.cache / declaration.stem)


async def _reported(
    step: Callable[[Project, tuple[Faces, ...]], Awaitable[Outcome[tuple[Built, ...]]]],
    state: Literal["checked", "approved"] | None,
    declaration: Path,
    /,
    *names: str,
    output: Path | None = None,
    folders: Folders,
) -> AsyncIterator[Outcome[Report]]:
    """Process the selected families concurrently and report each face as its family finishes.

    Args:
        step: Operation to run for each family.
        state: State to report for each face, or None to keep its build state.
        declaration: File declaring the set.
        names: Families or faces, the whole set without one.
        output: Folder of the set's sources, fonts and findings, in the program's cache folder when omitted.
        folders: Folders of the program.

    Yields:
        A report for every built face, selected face that passes, or approved text face, or the faults of its family.
    """
    match _opened(declaration, names, output, folders):
        case Error(faults):
            yield Error(faults)
        case Ok(project):
            async with as_completed(*(step(project, family) for family in project.families)) as finished:
                async for family in finished:
                    match family.return_value:
                        case Error(faults):
                            yield Error(faults)  # ruff: ignore[yield-in-context-manager-in-async-generator]
                        case Ok(builds):
                            for done in builds:
                                yield Ok(done.reported(state))  # ruff: ignore[yield-in-context-manager-in-async-generator]


# --- [COMPOSITION] ----------------------------------------------------------------------

build = partial(_reported, Project.build, None)
check = partial(_reported, Project.check, "checked")
approve = partial(_reported, Project.approve, "approved")
