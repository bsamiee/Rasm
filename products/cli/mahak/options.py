"""Shared CLI option groups for selection, reference/design sources, and rendering machines."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from dataclasses import dataclass
import functools
from pathlib import Path
import shlex
from threading import Lock
from typing import Annotated, Final

from cyclopts import Group, Parameter
from cyclopts.types import NonNegativeInt, PositiveFloat, PositiveInt
from expression import Ok

from rasm.mahak.rendering.press import PressSource
from rasm.mahak.rendering.workers import Renderer
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.catalog import Catalog, portable_spec
from rasm.mahak.subjects.designs import open_materials
from rasm.mahak.views.frames import Conditions
from rasm.mahak.views.lights import Light
from rasm.mahak.views.shots import View
from rasm.records.faults import completed, Outcome

# --- [VALUES] ---------------------------------------------------------------------------

_DRAWING_GROUP: Final = Group.create_ordered("Drawing")

# --- [TYPES] ----------------------------------------------------------------------------


@Parameter(name="*")
@dataclass(frozen=True, slots=True, kw_only=True)
class Selection:
    """The medium supplies the views and each view supplies its lights."""

    thickness: Annotated[PositiveFloat | None, Parameter(help="Thickness in meters for views lit from behind.")] = None
    seed: Annotated[NonNegativeInt, Parameter(help="Seed for crop positions, views and trial order.")] = 0
    view: Annotated[
        tuple[View, ...],
        Parameter(
            consume_multiple=True,
            show_default=False,
            group=_DRAWING_GROUP,
            help="Views to draw, each at its own width, camera and lights. A comparison takes all of its medium when omitted. `sheet hand loupe microscope tilted` shows a print whole, at 10 cm, 1 cm and 1 mm, and leaning into the light.",
        ),
    ] = ()
    light: Annotated[
        tuple[str, ...],
        Parameter(
            consume_multiple=True,
            show_default=False,
            group=_DRAWING_GROUP,
            completer=lambda _: tuple(Light),
            converter=lambda _, tokens: tuple(portable_spec(token.value) for token in tokens),
            help=f"Use each view's lights by default. Choose from {', '.join(Light)} where the view permits, or light every view with an HDR or EXR file or a Poly Haven sky such as `kloofendal_43d_clear`.",
        ),
    ] = ()
    pixels: Annotated[PositiveInt | None, Parameter(group=_DRAWING_GROUP, help="Columns and rows of a drawn still, those of its view when omitted.")] = None

    def resolve_lights(self, cache: Path, /) -> Outcome[tuple[Conditions, ...]]:
        """Preserves light order, including photographed skies."""
        return completed(Conditions(light=word).resolve_lighting(Path(), cache) for word in self.light or Light)


class ConfiguredPath(Path):
    """A configured path yields to a study's saved source."""

    __slots__ = ()


@Parameter(name="*")
@dataclass(frozen=True, slots=True, kw_only=True)
class Sources:
    """A file selects a material build. A directory supplies the print processor."""

    library: Annotated[
        tuple[Path, ...],
        Parameter(
            consume_multiple=True,
            show_default=False,
            converter=lambda _, tokens: tuple(Path(portable_spec(token.value)) for token in tokens),
            help="Search these folders and their subfolders for a reference by folder title or title/file.",
        ),
    ] = ()
    source: Annotated[
        Path | None,
        Parameter(
            group=_DRAWING_GROUP,
            converter=lambda _, tokens: (Path if tokens[0].source == "cli" else ConfiguredPath)(tokens[0].value).expanduser().resolve(),
            help="Built material library or include root for prints. Materials use the installed library by default.",
        ),
    ] = None
    revision: Annotated[str, Parameter(group=_DRAWING_GROUP, show_default=False, help="Git revision of the include root for prints. The files as they stand when omitted.")] = ""

    @contextmanager
    def open_catalog(
        self, cache: Path, /, *, medium: Medium | None = None, width: float | None = None, rate: float | None = None, materials: str = "", remember: Callable[[str], Outcome[object]] = Ok
    ) -> Generator[Catalog]:
        """Concurrent subjects share one material build and one print source for this catalog."""

        def once[T](load: Callable[[], T], /) -> Callable[[], T]:
            cached, lock = functools.cache(load), Lock()

            def synchronized() -> T:
                with lock:
                    return cached()

            return synchronized

        with ExitStack() as scope:
            yield Catalog(
                cache=cache,
                library=tuple(folder.expanduser() for folder in self.library),
                materials=once(functools.partial(open_materials, cache / "materials", self.source, self.revision, materials, remember)),
                press=once(functools.partial(PressSource.open, scope, self.source, self.revision)),
                medium=medium,
                width=width,
                rate=rate,
            )


@Parameter(name="*", group=_DRAWING_GROUP)
@dataclass(frozen=True, slots=True, kw_only=True)
class Machines:
    """Local drawing uses one Blender process at a time."""

    worker: Annotated[str, Parameter(show_default=False, help="Words that run a shell line on another machine that has Mahak installed, such as `ssh studio`. This machine draws when omitted.")] = ""
    workers: Annotated[PositiveInt, Parameter(help="Drawings the `--worker` words may run side by side. This machine draws one at a time.")] = 1
    blender: Annotated[Path | None, Parameter(help="Blender that draws on this machine, else `BLENDER_BIN`, `blender` on `PATH` or the installed application.")] = None

    async def open_renderer(self, cache: Path, /) -> Outcome[Renderer]:
        """Starts the worker pool only when a drawing needs it."""
        return await Renderer.open(tuple(shlex.split(self.worker)), self.workers, cache, self.blender)
