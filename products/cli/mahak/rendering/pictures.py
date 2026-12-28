"""Pictures of a subject at any width, in any light and as a study views it, for whoever is making it."""

from collections.abc import AsyncGenerator, Mapping
import copy
from functools import partial
from itertools import batched, chain, product
from pathlib import Path
import re
from typing import Annotated, override

from anyio import to_thread
from cyclopts import Parameter
from cyclopts.types import PositiveFloat
from expression import Error, Ok
import msgspec

from rasm.cli.folders import Folders
from rasm.mahak.rendering import workers
from rasm.mahak.rendering.drawings import Drawing
from rasm.mahak.rendering.settings import formed, Machines, Selection, Sources
from rasm.mahak.rendering.shaders import Shaders
from rasm.mahak.subjects.sources import Evidence, Subject
from rasm.mahak.tasks import gathered
from rasm.mahak.views.frames import Conditions, Frame, requested, Side, STANDARD
from rasm.mahak.views.lights import Light
from rasm.mahak.views.shots import STILL, View
from rasm.mahak.views.windows import placed
from rasm.records.faults import combined, completed, Fault, Outcome, Reason
from rasm.records.files import atomic_write, read_bytes
from rasm.records.hashes import content_hash
from rasm.records.iterables import grouped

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
    light: str
    thickness: float | None = None
    backdrop: float | None = None
    revision: str = ""
    file: Path
    faults: tuple[str, ...] = ()

    @override
    def __str__(self) -> str:
        return " ".join((str(self.file), *(f"({fault})" for fault in self.faults)))


class Piece(msgspec.Struct, frozen=True, kw_only=True):
    """A subject ready to draw, or one sheet of a print."""

    subject: str
    drawing: Drawing

    @property
    def revision(self) -> str:
        """The one of the shader source that forms it, empty for maps."""
        return self.drawing.provenance.revision if self.drawing.files else ""

    def file(self, frame: Frame, seed: int, /) -> str:
        """Names a picture by its subject, view or width, light, place and revision, and by a few digits of all its pixels follow from, which tell apart two designs of one name."""
        subject = re.sub(r"[^\w+.]+", "-", self.subject).strip("-")[:120]
        content = content_hash(Picture, self.drawing.name, frame.columns, frame.rig, seed).hex()[:6]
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

        return (await to_thread.run_sync(lambda: evidence.bind(kept))).default_with(lambda faults: (Error(faults),))

    def _picture(self, frame: Frame, file: Path, held: Evidence, /) -> Outcome[Picture]:
        whole, bounds = frame.shot.whole, self.drawing.bounds
        match bounds:
            case None if whole:
                return Error(Fault.of(Reason.OUTSIDE, self.subject, frame.view, member="views of a stated width, as it has no end"))
            case (across, down) if not whole and frame.width > min(across, down):
                return Error(Fault.of(Reason.OUTSIDE, self.subject, f"{frame.width:g}", member=f"a width up to {min(across, down):g} m"))
            case _ if not file.is_file():
                return Error(Fault.of(Reason.ABSENT, self.subject, "; ".join(held.omitted) or None, member=f"picture {file.name}"))
            case _:
                width = whole * bounds[0] if whole and bounds is not None else frame.width
                return Ok(
                    Picture(
                        subject=self.subject, view=frame.view, width=width, light=frame.light, thickness=frame.thickness, backdrop=frame.backdrop, revision=self.revision, file=file, faults=held.faults
                    )
                )


# --- [OPERATIONS] -----------------------------------------------------------------------


async def draw(
    *subjects: str,
    width: Annotated[tuple[PositiveFloat, ...], Parameter(consume_multiple=True)] = (),
    backdrop: PositiveFloat | None = None,
    output: Path = Path(),
    selection: Selection | None = None,
    sources: Sources | None = None,
    machines: Machines | None = None,
    folders: Folders,
) -> AsyncGenerator[Outcome[Picture]]:
    """Draw subjects square on at any width, or as a study views them, and keep each picture that is already there.

    Without subjects it draws the request the current folder holds and prints the path of each finished window, which is
    how another machine draws.

    Args:
        subjects: Presets, design JSON, rows of comparison lists, folders of maps or titles of the library.
        width: Meters a picture taken straight above spans, in overcast light unless `--light` names others.
        backdrop: Meters from the surface to a ruled grid behind it, in light from behind.
        output: Folder the pictures go to.
        selection: What is drawn.
        sources: Where a word is looked up.
        machines: What draws.
        folders: Folders drawn views are kept in.

    Yields:
        Every picture asked for as its subject is done, or the faults that left it undrawn.
    """
    chosen = selection or Selection()
    match subjects, (*width, *chosen.view):
        case (), _:
            answered = await to_thread.run_sync(workers.draw, Path(), None if machines is None else machines.blender)
            for faults in (answered.error,) if isinstance(answered, Error) else ():
                yield Error(faults)
            return
        case _, ():
            yield Error(Fault.of(Reason.UNMET, "draw", member="--width or --view"))
            return
        case _:
            pass
    looked, drawing = sources or Sources(), machines or Machines()
    catalog = looked.catalog(folders.cache)

    def ready() -> tuple[Outcome[Piece], ...]:
        with looked.snapshot() as library:
            read = tuple(named.bind(partial(prepared, library)) for named in chain.from_iterable(map(catalog.subjects, subjects)))
        return tuple(piece for outcome in read for piece in (tuple(map(Ok, outcome.ok)) if isinstance(outcome, Ok) else (outcome,)))

    def asked(lights: tuple[Conditions, ...], /) -> tuple[Frame, ...]:
        above = lights if chosen.light else STANDARD[:1]
        stills = (frame for frame in requested(Side.CANDIDATE, dict.fromkeys(chosen.view), lights, thickness=chosen.thickness) if frame.light and not frame.moving)
        return (
            *(framed(across, stated, pixels=chosen.pixels or STILL, thickness=chosen.thickness, backdrop=backdrop) for across, stated in product(dict.fromkeys(width), above)),
            *(copy.replace(frame, columns=chosen.pixels or frame.columns, rows=chosen.pixels or frame.rows) for frame in stills),
        )

    lights = await to_thread.run_sync(chosen.lights, folders.cache)
    match combined(lights, await drawing.opened(folders.cache)).map(lambda lights, renderer: (asked(lights), renderer)):
        case Error(faults):
            yield Error(faults)
            return
        case Ok((frames, renderer)):
            pieces = await to_thread.run_sync(ready)

    async def pictured(piece: Outcome[Piece], /) -> tuple[Outcome[Picture], ...]:
        match piece:
            case Ok(held):
                return await held.drawn(renderer, frames, output, chosen.seed)
            case Error() as refused:
                return (refused,)

    for group in batched(pieces, drawing.workers, strict=False):
        for outcome in chain.from_iterable(await gathered(*map(pictured, group))):
            yield outcome


def framed(across: float, stated: Conditions, /, *, pixels: int, thickness: float | None, backdrop: float | None) -> Frame:
    """States one square picture taken straight above a panel in a light, its setting named by the lengths that decide it."""
    slab, grid = (thickness, backdrop) if stated.light == Light.TRANSMITTED else (None, None)
    lengths = ((across, ""), (slab, "-thick"), (grid, "-to-grid"))
    setting = "-".join(f"{f'{meters:g}m' if meters >= 1.0 else f'{1000.0 * meters:g}mm'}{use}" for meters, use in lengths if meters is not None)
    return Frame.of(Side.CANDIDATE, copy.replace(stated, setting=setting, width=across, thickness=slab, backdrop=grid), (pixels, pixels))


def prepared(library: Outcome[Shaders], subject: Subject, /) -> Outcome[tuple[Piece, ...]]:
    """Forms the surfaces of a subject, one for each sheet of a print, or refuses pictures, which need no drawing."""

    def pieces(held: Evidence | Mapping[str, Drawing], /) -> Outcome[tuple[Piece, ...]]:
        match held:
            case Evidence():
                return Error(Fault.of(Reason.OUTSIDE, "draw", subject.word, member="a design or a map set"))
            case drawings:
                return Ok(tuple(Piece(subject="-".join(filter(None, (subject.name, name))), drawing=drawing) for name, drawing in drawings.items()))

    return subject.source.shown(subject.name, library.map(lambda source: partial(formed, source))).bind(pieces)
