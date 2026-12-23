"""Commands for sourcing, building, verifying, approving, and publishing a declared font set."""

from collections.abc import Awaitable, Callable
from functools import partial
from pathlib import Path
from typing import Annotated

from cyclopts import Parameter

from rasm.foundry.builds import Builds, Report
from rasm.records.faults import Outcome

# --- [OPERATIONS] -----------------------------------------------------------------------


async def _performed(
    action: Callable[[Builds], Awaitable[Outcome[tuple[Report, ...]]]], declaration: Path, /, name: str | None = None, *, output: Path, cache: Annotated[Path, Parameter(parse=False)]
) -> Outcome[tuple[Report, ...]]:
    """Applies an operation to the selected faces of a font set.

    Args:
        action: Operation to apply to the opened set.
        declaration: Font set declaration.
        name: Set, family, ornament set, typographic family, or PostScript name, `None` for the whole set.
        output: Folder the set's sources, binaries, and check reports write to.
        cache: Cache folder for Unicode joining data.

    Returns:
        Per-face reports in declaration order, or the faults from opening the set or running the operation.
    """
    return await Builds.opened(declaration, name, output=output, cache=cache).abind(action)


source = partial(_performed, Builds.source)
build = partial(_performed, Builds.build)
check = partial(_performed, Builds.check)
approve = partial(_performed, Builds.approve)
run = partial(_performed, Builds.run)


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
    return await _performed(partial(Builds.publish, destination=destination), declaration, name, output=output, cache=cache)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["approve", "build", "check", "publish", "run", "source"]
