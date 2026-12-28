"""The options every command that draws shares: what is drawn, where designs and references are looked up, and which machines draw them."""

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
from expression import Error, Ok

from rasm.mahak.rendering.shaders import Shaders, shaders
from rasm.mahak.rendering.workers import Renderer
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.catalog import Catalog, lasting
from rasm.mahak.views.frames import Conditions
from rasm.mahak.views.lights import Light
from rasm.mahak.views.shots import View
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.files import atomic_write, copy_files
from rasm.records.hashes import ContentHash
from rasm.textures.materials.library import MaterialLibrary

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


class Configured(Path):
    """A default path from a variable or settings file, which leaves a study's own library in place."""

    __slots__ = ()


@Parameter(name="*")
@dataclass(frozen=True, slots=True, kw_only=True)
class Sources:
    """Where to find references, a material library and the source of a press."""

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
        Parameter(
            group=DRAWING,
            converter=lambda _, tokens: (Path if tokens[0].source == "cli" else Configured)(tokens[0].value).expanduser().resolve(),
            help="Built material library or include root for prints. Materials use the installed library by default.",
        ),
    ] = None
    revision: Annotated[str, Parameter(group=DRAWING, show_default=False, help="Git revision of the include root for prints. The files as they stand when omitted.")] = ""

    @contextmanager
    def catalog(
        self,
        cache: Path,
        /,
        *,
        medium: Medium | None = None,
        width: float | None = None,
        rate: float | None = None,
        materials: str = "",
        remember: Callable[[str], Outcome[object]] = Ok,
    ) -> Generator[Catalog]:
        """Opens a library or takes a copy of a press once, when a design first needs it."""
        source, lock = self.source, Lock()
        root = source is not None and source.is_dir()

        def once[T](read: Callable[[], T], /) -> Callable[[], T]:
            held = functools.cache(read)

            def opened() -> T:
                with lock:
                    return held()

            return opened

        @once
        def library() -> Outcome[MaterialLibrary]:
            folder = cache / "materials"
            if self.revision:
                cause = "A Git revision applies to print source alone. A built library is identified by its content"
                return Error(Fault.of(Reason.INVALID, "--revision", f"{cause}. Build with `nx build rasm-materials -c release` and give --source the path of the library"))

            if materials:
                return MaterialLibrary.open(path=folder / materials / "materials")

            def kept(library: MaterialLibrary, /) -> Outcome[MaterialLibrary]:
                files = library.native.files
                binary = files[0]
                base = binary.stem.removeprefix("lib")
                meshes = "rasm-meshes"
                beside = (binary.parent, binary.parent.parent / meshes)
                paths = (*files, binary.with_name(f"{base}.json"))
                names = {file.name.replace(base, "materials"): file for file in paths}
                other = (binary.name.replace(base, meshes), f"{meshes}.json")
                names.update(next(({name: directory / name for name in other} for directory in beside if (directory / other[0]).is_file()), {}))

                def saved(identity: ContentHash, /) -> Outcome[MaterialLibrary]:
                    revision = identity.hex()
                    home = folder / revision
                    stored = Ok(home) if home.is_dir() else atomic_write(home, lambda stage: copy_files((file, stage / name) for name, file in names.items()))
                    return stored.bind(lambda path: MaterialLibrary.open(path=path / "materials")).bind(lambda opened: remember(revision).map(lambda _: opened))

                return library.native.identity.bind(saved)

            if source is None or root:
                return MaterialLibrary.open().bind(kept)
            path = source.with_suffix("") if source.suffix in {".so", ".dylib", ".dll", ".json"} else source
            base = path.with_name(path.name.removeprefix("lib")) if source.suffix in {".so", ".dylib"} else path
            return MaterialLibrary.open(path=base).bind(kept)

        with ExitStack() as scope:

            @once
            def press() -> Outcome[Shaders]:
                if source is None or not root:
                    return Error(Fault.of(Reason.UNMET, "a print", member="--source, the include root of its press"))
                return shaders(scope, source, self.revision)

            yield Catalog(cache=cache, library=tuple(folder.expanduser() for folder in self.library), materials=library, press=press, medium=medium, width=width, rate=rate)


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
