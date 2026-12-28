"""Shared CLI option groups for selection, reference/design sources, and rendering machines."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager, ExitStack
from dataclasses import dataclass
import functools
from pathlib import Path
import shlex
from threading import Lock
from typing import Annotated, Final

from cyclopts import Group, Parameter
from cyclopts.types import NonNegativeInt, PositiveFloat, PositiveInt
from expression import Error, Ok

from rasm.mahak.rendering.drawings import LIBRARY_STEM, pack_library
from rasm.mahak.rendering.prints import open_press_source, PressSource
from rasm.mahak.rendering.workers import Renderer
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.catalog import Catalog, portable_spec
from rasm.mahak.views.frames import Conditions
from rasm.mahak.views.lights import Light
from rasm.mahak.views.shots import View
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.files import atomic_write, copy_files
from rasm.textures.materials.library import MaterialLibrary

# --- [VALUES] ---------------------------------------------------------------------------

_DRAWING_GROUP: Final = Group.create_ordered("Drawing")

# --- [TYPES] ----------------------------------------------------------------------------


@Parameter(name="*")
@dataclass(frozen=True, slots=True, kw_only=True)
class Selection:
    """View, light, resolution, thickness, and seed options shared by compare and draw commands."""

    thickness: Annotated[PositiveFloat | None, Parameter(help="Meters light from behind crosses in the substance, which adds its views in that light.")] = None
    seed: Annotated[NonNegativeInt, Parameter(help="Seed of the places crops and views are taken at, and of the order of trials.")] = 0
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
            help=f"Lights to draw in: {', '.join(Light)}, each in the views that have it, or a photographed sky by its file or its name at Poly Haven, such as `kloofendal_43d_clear`, in every view with a light. Those of each view when omitted.",
        ),
    ] = ()
    pixels: Annotated[PositiveInt | None, Parameter(group=_DRAWING_GROUP, help="Columns and rows of a drawn still, those of its view when omitted.")] = None

    def resolve_lights(self, cache: Path, /) -> Outcome[tuple[Conditions, ...]]:
        """Resolves requested lights (or all standard lights), fetching photographed skies into `cache`."""
        return completed(Conditions(light=word).resolve_lighting(Path(), cache) for word in self.light or Light)


class ConfiguredPath(Path):
    """Path populated from configuration or environment rather than an explicit CLI argument."""

    __slots__ = ()


@Parameter(name="*")
@dataclass(frozen=True, slots=True, kw_only=True)
class Sources:
    """Reference libraries, built material library path, and print include root."""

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
        """Opens a catalog whose material library and print press sources initialize lazily on first use."""
        source, lock = self.source, Lock()
        is_dir = source is not None and source.is_dir()

        def once[T](load: Callable[[], T], /) -> Callable[[], T]:
            cached = functools.cache(load)

            def synchronized() -> T:
                with lock:
                    return cached()

            return synchronized

        @once
        def load_materials() -> Outcome[MaterialLibrary]:
            home, build = cache / "materials", "`nx run-many -t build -p rasm-materials rasm-meshes -c release` makes one, and --source takes its path"
            if self.revision:
                return Error(Fault.of(Reason.OUTSIDE, "--revision", f"a material, whose library is known by its content. {build}", member="the source of a press alone"))
            if materials and (home / materials).is_dir():
                return MaterialLibrary.open(path=home / materials / LIBRARY_STEM)

            def cache_library(held: tuple[str, Mapping[str, Path]], /) -> Outcome[MaterialLibrary]:
                (own, files), target = held, home / held[0]
                if materials not in {"", own}:
                    return Error(Fault.of(Reason.ABSENT, home, f"This study was drawn by it. --source with {own} draws it anew", member=f"material library {materials}"))
                stored = Ok(target) if target.is_dir() else atomic_write(target, lambda stage: copy_files((file, stage / name) for name, file in files.items()), overwrite=False)
                found = stored.or_else_with(lambda faults: Ok(target) if target.is_dir() else Error(faults)).bind(lambda path: MaterialLibrary.open(path=path / LIBRARY_STEM))
                return found.bind(lambda library: remember(own).map(lambda _: library))

            if source is None or is_dir:
                installed = MaterialLibrary.open().map_error(lambda faults: Fault.of(Reason.UNMET, "a material", f"{faults[0].message}. {build}", member="a built material library"))
                return installed.bind(pack_library).bind(cache_library)
            path = source.with_suffix("") if source.suffix in {".so", ".dylib", ".dll", ".json", ".metallib"} else source
            return MaterialLibrary.open(path=path.with_name(path.name.removeprefix("lib"))).bind(pack_library).bind(cache_library)

        with ExitStack() as scope:

            @once
            def load_press() -> Outcome[PressSource]:
                return open_press_source(scope, source, self.revision) if source is not None and is_dir else Error(Fault.of(Reason.UNMET, "a print", member="--source, the include root of its press"))

            yield Catalog(cache=cache, library=tuple(folder.expanduser() for folder in self.library), materials=load_materials, press=load_press, medium=medium, width=width, rate=rate)


@Parameter(name="*", group=_DRAWING_GROUP)
@dataclass(frozen=True, slots=True, kw_only=True)
class Machines:
    """Local Blender executable or remote worker command for rendering surface regions."""

    worker: Annotated[str, Parameter(show_default=False, help="Words that run a shell line on another machine that has Mahak installed, such as `ssh studio`. This machine draws when omitted.")] = ""
    workers: Annotated[PositiveInt, Parameter(help="Drawings the `--worker` words may run side by side. This machine draws one at a time.")] = 1
    blender: Annotated[Path | None, Parameter(help="Blender that draws on this machine, else `BLENDER_BIN`, `blender` on `PATH` or the installed application.")] = None

    async def open_renderer(self, cache: Path, /) -> Outcome[Renderer]:
        """Opens a renderer backed by this machine or remote workers, caching rendered views under `cache`."""
        return await Renderer.open(tuple(shlex.split(self.worker)), self.workers, cache, self.blender)
