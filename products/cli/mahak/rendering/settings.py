"""The options every command that draws shares: what is drawn, where designs and references are looked up, and which machines draw them."""

from collections.abc import Generator
from contextlib import contextmanager, ExitStack
from dataclasses import dataclass
from pathlib import Path
import shlex
import subprocess
from typing import Annotated, Final

from cyclopts import Group, Parameter
from cyclopts.types import NonNegativeInt, PositiveFloat, PositiveInt
from expression import Error, Ok

from rasm.mahak.rendering.drawings import Drawing
from rasm.mahak.rendering.prints import printed
from rasm.mahak.rendering.shaders import designed, Shaders, shaders
from rasm.mahak.rendering.workers import Renderer
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.catalog import Catalog, lasting
from rasm.mahak.subjects.designs import Design
from rasm.mahak.views.frames import Conditions
from rasm.mahak.views.lights import Light
from rasm.mahak.views.shots import View
from rasm.records.faults import completed, Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

DRAWING: Final = Group.create_ordered("Drawing")

# --- [TYPES] ----------------------------------------------------------------------------


@Parameter(name="*")
@dataclass(frozen=True, slots=True, kw_only=True)
class Selection:
    """What is drawn of a surface, and where on it."""

    thickness: Annotated[PositiveFloat | None, Parameter(help="Meters light from behind crosses in the substance, which adds its views in that light.")] = None
    seed: Annotated[NonNegativeInt, Parameter(help="Seed of the places crops and views are taken at, and of the order of trials.")] = 0
    view: Annotated[
        tuple[View, ...],
        Parameter(
            consume_multiple=True,
            show_default=False,
            group=DRAWING,
            help="Views to draw, each at its own width, camera and lights. A comparison takes all of its medium when omitted. `sheet hand loupe microscope tilted` shows a print whole, at 10 cm, 1 cm and 1 mm, and leaning into the light.",
        ),
    ] = ()
    light: Annotated[
        tuple[str, ...],
        Parameter(
            consume_multiple=True,
            show_default=False,
            group=DRAWING,
            completer=lambda _: tuple(Light),
            converter=lambda _, tokens: tuple(lasting(token.value) for token in tokens),
            help=f"Lights to draw in: {', '.join(Light)}, each in the views that have it, or a photographed sky by its file or its name at Poly Haven, such as `kloofendal_43d_clear`, in every view with a light. Those of each view when omitted.",
        ),
    ] = ()
    pixels: Annotated[PositiveInt | None, Parameter(group=DRAWING, help="Columns and rows of a drawn still, those of its view when omitted.")] = None

    def lights(self, cache: Path, /) -> Outcome[tuple[Conditions, ...]]:
        """The lights to draw in, the standard ones where none is named, with each photographed sky fetched once into a cache."""
        return completed(Conditions(light=word).lit(Path(), cache) for word in self.light or Light)


@Parameter(name="*")
@dataclass(frozen=True, slots=True, kw_only=True)
class Sources:
    """Folders a word is looked up in when it is no path."""

    library: Annotated[
        tuple[Path, ...],
        Parameter(
            consume_multiple=True,
            show_default=False,
            converter=lambda _, tokens: tuple(Path(lasting(token.value)) for token in tokens),
            help="Folders holding references by title, each a map set or a folder with a `captures.json`.",
        ),
    ] = ()
    source: Annotated[
        Path | None,
        Parameter(group=DRAWING, converter=lambda _, tokens: Path(lasting(tokens[0].value)), help="Include root of the native library, which forms presets and designs of materials and prints."),
    ] = None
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
        return await Renderer.open(tuple(shlex.split(self.worker)), self.workers, cache, self.blender)


# --- [OPERATIONS] -----------------------------------------------------------------------


def formed(source: Shaders, design: Design, subject: str, /) -> Outcome[Drawing]:
    """Resolves a design by the native library, a print or stages laid over each other."""
    return (printed if design.document.printed else designed)(design, source, subject)


def _lent(scope: ExitStack, source: Path, revision: str, /) -> Outcome[Shaders]:
    try:
        return Ok(scope.enter_context(shaders(source.expanduser(), revision)))
    except (OSError, subprocess.SubprocessError) as error:
        return Error(Fault.of(Reason.UNREADABLE, f"the native library of --source {source}{f' at --revision {revision}' if revision else ''}", error))
