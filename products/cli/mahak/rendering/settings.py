"""The options every command that draws shares: where designs and references are looked up, and which machines draw them."""

from collections.abc import Generator
from contextlib import contextmanager, ExitStack
from dataclasses import dataclass
from pathlib import Path
import shlex
import subprocess
from typing import Annotated, Final

from anyio import CapacityLimiter
from cyclopts import Group, Parameter
from cyclopts.types import PositiveInt
from expression import Error, Ok

from rasm.mahak.rendering.drawings import Drawing
from rasm.mahak.rendering.prints import printed
from rasm.mahak.rendering.shaders import designed, Shaders, shaders
from rasm.mahak.rendering.workers import Renderer
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.catalog import Catalog
from rasm.mahak.subjects.surfaces import Design
from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

DRAWING: Final = Group.create_ordered("Drawing")

# --- [TYPES] ----------------------------------------------------------------------------


@Parameter(name="*")
@dataclass(frozen=True, slots=True, kw_only=True)
class Sources:
    """Folders a word is looked up in when it is no path."""

    library: Annotated[tuple[Path, ...], Parameter(consume_multiple=True, show_default=False, help="Folders holding references by title, each a map set or a folder with a `captures.json`.")] = ()
    source: Annotated[Path | None, Parameter(group=DRAWING, help="Include root of the native library, which forms presets and designs of materials and prints.")] = None
    revision: Annotated[str, Parameter(group=DRAWING, show_default=False, help="Git revision of the native library to form them by. The files as they stand when omitted.")] = ""

    def catalog(self, cache: Path, /, *, medium: Medium | None = None, width: float | None = None, rate: float | None = None) -> Catalog:
        """Looks words up in these folders, photographs a camera wrote in its own format developed into a cache."""
        return Catalog(cache=cache, library=tuple(folder.expanduser() for folder in self.library), presets=self.source is not None, medium=medium, width=width, rate=rate)

    @contextmanager
    def snapshot(self) -> Generator[Outcome[Shaders]]:
        """Lends the native library as it stands now or as its revision has it, or says why there is none."""
        with ExitStack() as scope:
            match self.source:
                case None:
                    yield Error(Fault.of(Reason.UNMET, "a design", member="--source, which forms it"))
                case source:
                    yield _lent(scope, source, self.revision)


@Parameter(name="*", group=DRAWING)
@dataclass(frozen=True, slots=True, kw_only=True)
class Machines:
    """What draws: a Blender of this machine, or of others that have Mahak installed."""

    worker: Annotated[str, Parameter(show_default=False, help="Words that run a shell line on another machine that has Mahak installed, such as `ssh studio`. This machine draws when omitted.")] = ""
    workers: Annotated[PositiveInt, Parameter(help="Drawings the `--worker` words may run side by side. This machine draws one at a time.")] = 1
    blender: Annotated[Path | None, Parameter(help="Blender that draws on this machine, else `BLENDER_BIN`, `blender` on `PATH` or the installed application.")] = None

    async def opened(self, cache: Path, /) -> Outcome[Renderer]:
        """Asks the machine what it draws with, drawn views being kept in a cache."""
        return await Renderer.open(tuple(shlex.split(self.worker)), CapacityLimiter(self.workers), cache, self.blender)


# --- [OPERATIONS] -----------------------------------------------------------------------


def formed(source: Shaders, design: Design, subject: str, /) -> Outcome[Drawing]:
    """Resolves a design by the native library, a print or stages laid over each other."""
    return (printed if design.document.printed else designed)(design, source, subject)


def _lent(scope: ExitStack, source: Path, revision: str, /) -> Outcome[Shaders]:
    try:
        return Ok(scope.enter_context(shaders(source.expanduser(), revision)))
    except (OSError, subprocess.SubprocessError) as error:
        return Error(Fault.of(Reason.UNREADABLE, f"the native library of --source {source}{f' at --revision {revision}' if revision else ''}", error))
