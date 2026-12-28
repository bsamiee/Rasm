"""Pictures of a subject at any width, in any light and as a study views it, for whoever is making it."""

from collections.abc import AsyncGenerator
from contextlib import nullcontext
from functools import partial
from itertools import batched, chain, product
from pathlib import Path
import re
import shlex
from typing import Annotated, override

from anyio import CapacityLimiter, to_thread
from cyclopts import Parameter
from cyclopts.types import NonNegativeInt, PositiveFloat, PositiveInt
from expression import Error, Ok
import msgspec

from rasm.cli.folders import Folders
from rasm.mahak.rendering import shaders, workers
from rasm.mahak.rendering.drawings import Drawing
from rasm.mahak.rendering.surfaces import surfaced
from rasm.mahak.subjects.captures import Evidence
from rasm.mahak.subjects.catalog import Catalog, Subject
from rasm.mahak.subjects.designs import Design
from rasm.mahak.tasks import gathered
from rasm.mahak.views.frames import Frame, requested, Side
from rasm.mahak.views.lights import Light
from rasm.mahak.views.shots import Form, View
from rasm.mahak.views.windows import placed
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.files import atomic_write, read_bytes
from rasm.records.hashes import content_hash
from rasm.records.mappings import grouped

# --- [TYPES] ----------------------------------------------------------------------------


class Picture(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """One picture: what it shows, the file that holds it and what makes its surface void.

    `view` is the one of a study it is taken by, none for one taken square on at a stated width. `width` is the meters
    it spans, `thickness` those light from behind crosses in the surface and `backdrop` those from there to a ruled
    grid. `revision` is the one of the shader source, empty for maps.
    """

    subject: str
    view: View | None = None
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
        """Names a picture by its subject, view or width, light, place and revision, and by a few digits of all its pixels follow from, which tell apart two designs of one name."""
        subject = re.sub(r"[^\w+.]+", "-", self.subject).strip("-")[:120]
        content = content_hash(Picture, self.drawing.name, frame.columns, frame.lighting, seed).hex()[:6]
        place = f"place{frame.place}" if frame.place else ""
        return f"{'-'.join(filter(None, (subject, frame.view, frame.setting, frame.light, place, self.revision, content)))}.png"

    async def drawn(self, renderer: workers.Renderer, frames: tuple[Frame, ...], folder: Path, seed: int, /) -> tuple[Outcome[Picture], ...]:
        """Draws the frames a folder has no picture of, windows of each view and width, and answers for all of them."""
        files = {frame.match: folder / self.file(frame, seed) for frame in frames}
        lacking = tuple(frame for frame in frames if not files[frame.match].is_file())
        alike = grouped(((frame.view, frame.width), frame) for frame in lacking)
        windows = tuple(window for group in alike.values() for window in placed(group, seed, bounds=self.drawing.bounds))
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
        whole = frame.view.shot.whole if frame.view is not None else 0
        match frame.light, frame.width or (whole * self.drawing.bounds[0] if self.drawing.bounds is not None else 0.0), self.drawing.bounds:
            case Light() as light, float(width), _ if width and file.is_file():
                return Ok(
                    Picture(subject=self.subject, view=frame.view, width=width, light=light, thickness=frame.thickness, backdrop=frame.backdrop, revision=self.revision, file=file, faults=held.faults)
                )
            case _, float(width), (across, down) if not whole and width > min(across, down):
                return Error(Fault.of(Reason.OUTSIDE, self.subject, f"{width:g}", member=f"a width up to {min(across, down):g} m"))
            case _, float(width), None if not width:
                return Error(Fault.of(Reason.OUTSIDE, self.subject, frame.view, member="views of a stated width, as it has no end"))
            case _:
                return Error(Fault.of(Reason.ABSENT, self.subject, "; ".join(held.omitted) or None, member=f"picture {file.name}"))


# --- [OPERATIONS] -----------------------------------------------------------------------


async def draw(
    *subjects: str,
    width: Annotated[tuple[PositiveFloat, ...], Parameter(consume_multiple=True)] = (),
    view: Annotated[tuple[View, ...], Parameter(consume_multiple=True)] = (),
    light: Annotated[tuple[Light, ...], Parameter(consume_multiple=True)] = (),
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
    folders: Folders,
) -> AsyncGenerator[Outcome[Picture]]:
    """Draw subjects square on at any width, or as a study views them, and keep each picture that is already there.

    Without subjects it draws the request the current folder holds and prints the path of each finished window, which is
    how another machine draws.

    Args:
        subjects: Preset chains, design JSON, rows of comparison lists, folders of maps or titles of the library.
        width: Meters a picture spans.
        view: Stills of a study, each at its own width, camera and lights. `sheet hand loupe microscope tilted` shows a print whole, at 10 cm, 1 cm and 1 mm, and leaning into the light.
        light: Lights to draw in, overcast for a width and all of its own for a view when omitted.
        thickness: Meters light from behind crosses in a slab. Without them the surface is a thin sheet.
        backdrop: Meters from the surface to a ruled grid behind it, in light from behind.
        pixels: Columns and rows of a picture.
        output: Folder the pictures go to.
        library: Folders holding references by title.
        source: Include root of the native library, which forms preset chains and designs of materials and prints.
        revision: Revision of the native library, or the files as they stand.
        seed: Seed of the place on the surface, which every light and revision shares.
        worker: Words that run a shell line on another machine that has Mahak installed, such as `ssh studio`.
        parallel: Workers drawing side by side.
        blender: Blender that draws.
        folders: Folders drawn views are kept in.

    Yields:
        Every picture asked for as its subject is done, or the faults that left it undrawn.
    """
    match subjects, (*width, *view):
        case (), _:
            answered = await to_thread.run_sync(workers.draw, Path(), blender)
            for faults in (answered.error,) if isinstance(answered, Error) else ():
                yield Error(faults)
            return
        case _, ():
            yield Error(Fault.of(Reason.UNMET, "draw", member="--width or --view"))
            return
        case _:
            stills = (frame for frame in requested(Side.CANDIDATE, dict.fromkeys(view), thickness=thickness) if frame.light in (light or Light) and not frame.moving)
            frames = (
                *(framed(across, lamp, pixels=pixels, thickness=thickness, backdrop=backdrop) for across, lamp in product(dict.fromkeys(width), dict.fromkeys(light or (Light.OVERCAST,)))),
                *(msgspec.structs.replace(frame, columns=pixels, rows=pixels, resolution=pixels) for frame in stills),
            )
    catalog = Catalog(cache=folders.cache, library=tuple(folder.expanduser() for folder in library), presets=source is not None)

    def ready() -> tuple[Outcome[Sheet], ...]:
        with nullcontext() if source is None else shaders.shaders(source, revision) as snapshot:
            return tuple(named.bind(partial(prepared, snapshot)) for named in chain.from_iterable(map(catalog.subjects, subjects)))

    match await workers.Renderer.open(tuple(shlex.split(worker)), CapacityLimiter(parallel), folders.cache, blender):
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
    """Resolves a subject into the surface it is drawn from."""
    revision = source.revision if source is not None and isinstance(subject.source, Design) else ""
    return surfaced(subject, source).map(lambda drawing: Sheet(subject=subject.name, revision=revision, drawing=drawing))
