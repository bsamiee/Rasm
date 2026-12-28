"""Pictures of a subject at any width and in any light, for whoever is making it."""

from collections.abc import AsyncGenerator
from contextlib import nullcontext
from functools import partial
from itertools import batched, chain, product
from pathlib import Path
import re
import shlex
import sys
from typing import Annotated, override

from anyio import CapacityLimiter, to_thread
from cyclopts import Parameter
from cyclopts.types import NonNegativeInt, PositiveFloat, PositiveInt
from expression import Error, Ok
import msgspec
import platformdirs

from rasm.mahak.rendering import shaders, workers
from rasm.mahak.rendering.drawings import Drawing, mapped
from rasm.mahak.subjects.captures import Captures, Evidence
from rasm.mahak.subjects.catalog import Catalog, Subject
from rasm.mahak.subjects.designs import Design
from rasm.mahak.subjects.maps import Maps
from rasm.mahak.tasks import gathered
from rasm.mahak.views.frames import Frame, Side
from rasm.mahak.views.lights import Light
from rasm.mahak.views.shots import Form
from rasm.mahak.views.windows import placed
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.files import atomic_write, read_bytes
from rasm.records.hashes import content_hash

# --- [TYPES] ----------------------------------------------------------------------------


class Picture(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """One picture taken square on: what it shows, the file that holds it and what makes its surface void.

    `width` is the meters it spans, `thickness` those light from behind crosses in the surface and `backdrop` those
    from there to a ruled grid. `revision` is the one of the shader source, empty for maps.
    """

    subject: str
    width: float
    light: Light
    thickness: float | None = None
    backdrop: float | None = None
    revision: str = ""
    file: Path
    faults: tuple[str, ...] = ()

    @override
    def __str__(self) -> str:
        return " ".join((str(self.file), *(f"({fault})" for fault in self.faults)))


class Sheet(msgspec.Struct, frozen=True, kw_only=True):
    """A subject ready to draw, with the revision of the shader source that forms it, empty for maps."""

    subject: str
    revision: str
    drawing: Drawing

    def file(self, frame: Frame, seed: int, /) -> str:
        """Names a picture by its subject, width, light and revision, and by a few digits of all its pixels follow from, which tell apart two designs of one name."""
        subject = re.sub(r"[^\w+.]+", "-", self.subject).strip("-")[:120]
        content = content_hash(Picture, self.drawing.name, frame.columns, frame.lighting, seed).hex()[:6]
        return f"{'-'.join(filter(None, (subject, frame.setting, frame.light, self.revision, content)))}.png"

    async def drawn(self, renderer: workers.Renderer, frames: tuple[Frame, ...], folder: Path, seed: int, /) -> tuple[Outcome[Picture], ...]:
        """Draws the frames a folder has no picture of, one window for each width, and answers for all of them."""
        files = {frame.match: folder / self.file(frame, seed) for frame in frames}
        lacking = tuple(frame for frame in frames if not files[frame.match].is_file())
        widths = dict.fromkeys(frame.width for frame in lacking)
        windows = tuple(window for across in widths for window in placed((frame for frame in lacking if frame.width == across), seed, bounds=self.drawing.bounds))
        nothing = Evidence(frames=(), identity=self.drawing.name, provenance=self.drawing.provenance)
        evidence = await renderer.drawn(self.drawing, windows) if windows else Ok(nothing)

        def kept(held: Evidence, /) -> Outcome[tuple[Outcome[Picture], ...]]:
            written = completed(read_bytes(path).bind(partial(atomic_write, files[frame.match])) for frame, path in held.frames)
            return written.map(lambda _: tuple(self._picture(frame, files[frame.match], held) for frame in frames))

        match await to_thread.run_sync(evidence.bind, kept):
            case Ok(pictures):
                return pictures
            case Error() as refused:
                return (refused,)

    def _picture(self, frame: Frame, file: Path, held: Evidence, /) -> Outcome[Picture]:
        match frame, self.drawing.bounds:
            case Frame(width=float(width), light=Light() as light), _ if file.is_file():
                return Ok(Picture(subject=self.subject, width=width, light=light, thickness=frame.thickness, backdrop=frame.backdrop, revision=self.revision, file=file, faults=held.faults))
            case Frame(width=float(width)), (across, down) if width > min(across, down):
                return Error(Fault.of(Reason.OUTSIDE, self.subject, f"{width:g}", member=f"a width up to {min(across, down):g} m"))
            case _:
                return Error(Fault.of(Reason.ABSENT, self.subject, "; ".join(held.omitted) or None, member=f"picture {file.name}"))


# --- [OPERATIONS] -----------------------------------------------------------------------


async def draw(
    *subjects: str,
    width: Annotated[tuple[PositiveFloat, ...], Parameter(consume_multiple=True)] = (),
    light: Annotated[tuple[Light, ...], Parameter(consume_multiple=True)] = (Light.OVERCAST,),
    thickness: PositiveFloat | None = None,
    backdrop: PositiveFloat | None = None,
    pixels: PositiveInt = 2048,
    output: Path = Path(),
    library: Annotated[tuple[Path, ...], Parameter(consume_multiple=True)] = (),
    source: Path | None = None,
    revision: str = "",
    seed: NonNegativeInt = 0,
    worker: str = "",
    parallel: Annotated[PositiveInt, Parameter(name="workers")] = 1,
    blender: Path | None = None,
) -> AsyncGenerator[Outcome[Picture]]:
    """Draw subjects square on at any width and light, and keep each picture that is already there.

    Without subjects it draws the request on standard input and answers with the pictures on standard output, which is
    how another machine draws.

    Args:
        subjects: Preset chains, design JSON, rows of comparison lists, folders of maps or titles of the library.
        width: Meters a picture spans.
        light: Lights every width is drawn in.
        thickness: Meters light from behind crosses in a slab. Without them the surface is a thin sheet.
        backdrop: Meters from the surface to a ruled grid behind it, in light from behind.
        pixels: Columns and rows of a picture.
        output: Folder the pictures go to.
        library: Folders holding references by title.
        source: Include root of the material library, which forms preset chains and designs.
        revision: Revision of the material library, or the files as they stand.
        seed: Seed of the place on the surface, which every light and revision shares.
        worker: Words put before `mahak draw` to draw on another machine.
        parallel: Workers drawing side by side.
        blender: Blender that draws.

    Yields:
        Every picture asked for as its subject is done, or the faults that left it undrawn.
    """
    match subjects, width:
        case (), _ if sys.stdin.isatty():
            yield Error(Fault.of(Reason.UNMET, "draw", member="a subject"))
            return
        case (), _:
            answered = await to_thread.run_sync(workers.draw, sys.stdin.buffer, sys.stdout.buffer, blender)
            for faults in (answered.error,) if isinstance(answered, Error) else ():
                yield Error(faults)
            return
        case _, ():
            yield Error(Fault.of(Reason.UNMET, "draw", member="--width"))
            return
        case _:
            frames = tuple(framed(across, lamp, pixels=pixels, thickness=thickness, backdrop=backdrop) for across, lamp in product(dict.fromkeys(width), dict.fromkeys(light)))
    catalog = Catalog(library=tuple(folder.expanduser() for folder in library), presets=source is not None)

    def ready() -> tuple[Outcome[Sheet], ...]:
        with nullcontext() if source is None else shaders.shaders(source, revision) as snapshot:
            return tuple(named.bind(partial(prepared, snapshot)) for named in chain.from_iterable(map(catalog.subjects, subjects)))

    match await workers.Renderer.open(tuple(shlex.split(worker)), CapacityLimiter(parallel), platformdirs.user_cache_path("mahak"), blender):
        case Error(faults):
            yield Error(faults)
            return
        case Ok(renderer):
            sheets = await to_thread.run_sync(ready)

    async def pictured(sheet: Outcome[Sheet], /) -> tuple[Outcome[Picture], ...]:
        match sheet:
            case Ok(held):
                return await held.drawn(renderer, frames, output, seed)
            case Error() as refused:
                return (refused,)

    for group in batched(sheets, parallel, strict=False):
        for outcome in chain.from_iterable(await gathered(*map(pictured, group))):
            yield outcome


def framed(across: float, light: Light, /, *, pixels: int, thickness: float | None, backdrop: float | None) -> Frame:
    """States one square picture taken straight above a panel, its setting named by the lengths that decide it."""
    slab, grid = (thickness, backdrop) if light is Light.TRANSMITTED else (None, None)
    lengths = ((across, ""), (slab, "-thick"), (grid, "-to-grid"))
    return Frame(
        side=Side.CANDIDATE,
        light=light,
        setting="-".join(f"{f'{meters:g}m' if meters >= 1.0 else f'{1000.0 * meters:g}mm'}{use}" for meters, use in lengths if meters is not None),
        form=Form.PANEL,
        width=across,
        elevation=90.0,
        thickness=slab,
        backdrop=grid,
        columns=pixels,
        rows=pixels,
        resolution=pixels,
    )


def prepared(source: shaders.Shaders | None, subject: Subject, /) -> Outcome[Sheet]:
    """Forms a design from the shader source, or measures the maps of a set."""
    match subject.source:
        case Design() as design if source is not None:
            return shaders.designed(design, source, subject.name).map(lambda drawing: Sheet(subject=subject.name, revision=source.revision, drawing=drawing))
        case Maps() as maps:
            return mapped(maps).map(lambda drawing: Sheet(subject=subject.name, revision="", drawing=drawing))
        case Design():
            return Error(Fault.of(Reason.UNMET, subject.name, member="--source, which forms it"))
        case Captures():
            return Error(Fault.of(Reason.OUTSIDE, "draw", subject.word, member="a design or a map set"))
