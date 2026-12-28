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
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.files import copy_files
from rasm.records.hashes import content_hash
from rasm.records.iterables import grouped

# --- [TYPES] ----------------------------------------------------------------------------


class Picture(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """One picture: what it shows, the file that holds it and what makes its surface void.

    `view` is the one of a study it is taken by, none for one taken square on at a stated width. `width` is the meters
    it spans, `thickness` those light from behind crosses in the surface and `backdrop` those from there to a ruled
    grid. `revision` is the one of the shader source, or what a map set states of its own.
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

    def file(self, frame: Frame, drawn: Path, /) -> str:
        """Names a picture by its subject, view or width, light, place and revision, and by a few digits of all its pixels follow from, by which it was `drawn` into a cache."""
        content, place = content_hash(Picture, drawn.parents[1].name, drawn.stem).hex()[:6], f"place{frame.place}" if frame.place else ""
        words = (self.subject.strip("-")[:120], frame.view, frame.setting, frame.light, place, self.drawing.provenance.revision, content)
        return f"{re.sub(r'[^\w+.]+', '-', '-'.join(filter(None, words)))}.png"

    async def drawn(self, renderer: workers.Renderer, frames: tuple[Frame, ...], folder: Path, seed: int, /) -> tuple[Outcome[Picture], ...]:
        """Draws frames into a folder, windows of each view and width, and answers for all of them. A view too wide for the surface is drawn narrower, and a stated width is refused."""
        asked = tuple(map(self._fitting, frames))
        alike = grouped(((frame.view, frame.width), frame) for fitting in asked for frame in fitting.map(lambda frame: (frame,)).default_value(()))
        windows = tuple(window for group in alike.values() for window in placed(group, seed, bounds=self.drawing.bounds))

        def kept(held: Evidence, /) -> Outcome[tuple[Outcome[Picture], ...]]:
            files = {frame.match: (frame, path, folder / self.file(frame, path)) for frame, path in held.frames}

            def picture(sought: Frame, /) -> Outcome[Picture]:
                if sought.match not in files:
                    return Error(Fault.of(Reason.ABSENT, self.subject, "; ".join(held.omitted) or None, member=f"picture {sought.match}"))
                frame, _, file = files[sought.match]
                stated = partial(Picture, subject=self.subject, revision=self.drawing.provenance.revision, file=file, faults=held.faults)
                return Ok(stated(view=frame.view, width=frame.width, light=frame.light, thickness=frame.thickness, backdrop=frame.backdrop))

            return copy_files((path, file) for _, path, file in files.values()).map(lambda _: tuple(fitting.bind(picture) for fitting in asked))

        evidence = await renderer.drawn(self.drawing, windows)
        return (await to_thread.run_sync(evidence.bind, kept)).default_with(lambda faults: (Error(faults),))

    def _fitting(self, frame: Frame, /) -> Outcome[Frame]:
        match self.drawing.bounds:
            case None if frame.shot.whole:
                return Error(Fault.of(Reason.OUTSIDE, self.subject, frame.view, member="views of a stated width, as it has no end"))
            case (across, down) if frame.view is None and frame.width > min(across, down):
                return Error(Fault.of(Reason.OUTSIDE, self.subject, f"{frame.width:g}", member=f"a width up to {min(across, down):g} m"))
            case _:
                return Ok(frame)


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
    """Draw subjects square on at any width, or as a study views them. A picture is drawn once for all its pixels follow from.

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
    chosen, looked, drawing = selection or Selection(), sources or Sources(), machines or Machines()
    if not subjects:
        if isinstance(answered := await to_thread.run_sync(workers.draw, Path(), drawing.blender), Error):
            yield answered
        return
    if not (width or chosen.view):
        yield Error(Fault.of(Reason.UNMET, "draw", member="--width or --view"))
        return
    catalog = looked.catalog(folders.cache)

    def asked(lights: tuple[Conditions, ...], /) -> tuple[Frame, ...]:
        above = lights if chosen.light else STANDARD[:1]
        stills = (frame for frame in requested(Side.CANDIDATE, dict.fromkeys(chosen.view), lights, thickness=chosen.thickness) if frame.light and not frame.moving)
        return (
            *(framed(across, stated, pixels=chosen.pixels or STILL, thickness=chosen.thickness, backdrop=backdrop) for across, stated in product(dict.fromkeys(width), above)),
            *(copy.replace(frame, columns=chosen.pixels or frame.columns, rows=chosen.pixels or frame.rows) for frame in stills),
        )

    def ready() -> tuple[Outcome[tuple[Piece, ...]], ...]:
        with looked.snapshot() as library:
            return tuple(named.bind(partial(prepared, library)) for named in chain.from_iterable(map(catalog.subjects, subjects)))

    lights = await to_thread.run_sync(chosen.lights, folders.cache)
    match combined(lights.map(asked), await drawing.opened(folders.cache)).outcome:
        case Error(faults):
            yield Error(faults)
            return
        case Ok((frames, renderer)):
            read = await to_thread.run_sync(ready)
    for refused in (outcome for outcome in read if isinstance(outcome, Error)):
        yield refused
    pieces = chain.from_iterable(outcome.default_value(()) for outcome in read)
    for group in batched(pieces, drawing.workers, strict=False):
        for outcome in chain.from_iterable(await gathered(*(piece.drawn(renderer, frames, output, chosen.seed) for piece in group))):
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
