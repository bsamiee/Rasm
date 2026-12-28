"""CLI `draw` command: renders subjects at stated widths, lights, or standard study views."""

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
from rasm.cli.tasks import gathered
from rasm.mahak.options import Machines, Selection, Sources
from rasm.mahak.rendering.drawings import Drawing
from rasm.mahak.rendering.workers import Renderer, run_worker
from rasm.mahak.subjects.sources import Evidence, Subject
from rasm.mahak.views.frames import Conditions, Frame, Side, STANDARD_LIGHTS, standard_frames
from rasm.mahak.views.lights import Light
from rasm.mahak.views.regions import place_regions
from rasm.mahak.views.shots import STILL_SIZE, View
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.files import copy_files
from rasm.records.hashes import content_hash
from rasm.records.iterables import grouped

# --- [TYPES] ----------------------------------------------------------------------------


class _RenderedImage(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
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


class _DrawTarget(msgspec.Struct, frozen=True, kw_only=True):
    subject: str
    drawing: Drawing

    def output_name(self, frame: Frame, drawn: Path, /) -> str:
        content, place = content_hash(_RenderedImage, drawn.parents[1].name, drawn.stem).hex()[:6], f"place{frame.place}" if frame.place else ""
        words = (self.subject.strip("-")[:120], frame.view, frame.setting, frame.light, place, self.drawing.provenance.revision, content)
        return f"{re.sub(r'[^\w+.]+', '-', '-'.join(filter(None, words)))}.png"

    async def render(self, renderer: Renderer, frames: tuple[Frame, ...], folder: Path, seed: int, /) -> tuple[Outcome[_RenderedImage], ...]:
        asked = tuple(map(self._validate_bounds, frames))
        alike = grouped(((frame.view, frame.width), frame) for fitting in asked for frame in fitting.map(lambda frame: (frame,)).default_value(()))
        regions = tuple(region for group in alike.values() for region in place_regions(group, seed, bounds=self.drawing.bounds))

        def copy_outputs(held: Evidence, /) -> Outcome[tuple[Outcome[_RenderedImage], ...]]:
            files = {frame.match_label: (frame, path, folder / self.output_name(frame, path)) for frame, path in held.frames}

            def to_image(sought: Frame, /) -> Outcome[_RenderedImage]:
                if sought.match_label not in files:
                    return Error(Fault.of(Reason.ABSENT, self.subject, "; ".join(held.omitted) or None, member=f"picture {sought.match_label}"))
                frame, _, file = files[sought.match_label]
                stated = partial(_RenderedImage, subject=self.subject, revision=self.drawing.provenance.revision, file=file, faults=held.faults)
                return Ok(stated(view=frame.view, width=frame.width, light=frame.light, thickness=frame.thickness, backdrop=frame.backdrop))

            return copy_files((path, file) for _, path, file in files.values()).map(lambda _: tuple(fitting.bind(to_image) for fitting in asked))

        evidence = await renderer.render(self.drawing, regions)
        return (await evidence.abind(lambda held: to_thread.run_sync(copy_outputs, held))).default_with(lambda faults: (Error(faults),))

    def _validate_bounds(self, frame: Frame, /) -> Outcome[Frame]:
        match self.drawing.bounds:
            case None if frame.shot.sheet_repeats:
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
) -> AsyncGenerator[Outcome[_RenderedImage]]:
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
        if isinstance(answered := await to_thread.run_sync(run_worker, Path(), drawing.blender), Error):
            yield answered
        return
    if not (width or chosen.view):
        yield Error(Fault.of(Reason.UNMET, "draw", member="--width or --view"))
        return

    def requested_frames(lights: tuple[Conditions, ...], /) -> tuple[Frame, ...]:
        above = lights if chosen.light else STANDARD_LIGHTS[:1]
        stills = (frame for frame in standard_frames(Side.CANDIDATE, dict.fromkeys(chosen.view), lights, thickness=chosen.thickness) if frame.light and not frame.is_clip)
        return (
            *(
                _square_frame(across, stated, pixels=chosen.pixels or STILL_SIZE, thickness=chosen.thickness, backdrop=backdrop)
                for across, stated in product(dict.fromkeys(width), above)
            ),
            *(copy.replace(frame, columns=chosen.pixels or frame.columns, rows=chosen.pixels or frame.rows) for frame in stills),
        )

    def load_targets() -> tuple[Outcome[tuple[_DrawTarget, ...]], ...]:
        with looked.open_catalog(folders.cache) as catalog:
            return tuple(named.bind(_resolve_targets) for named in chain.from_iterable(map(catalog.resolve_all, subjects)))

    lights = await to_thread.run_sync(chosen.resolve_lights, folders.cache)
    match combined(lights.map(requested_frames), await drawing.open_renderer(folders.cache)).outcome:
        case Error(faults):
            yield Error(faults)
            return
        case Ok((frames, renderer)):
            read = await to_thread.run_sync(load_targets)
    for refused in (outcome for outcome in read if isinstance(outcome, Error)):
        yield refused
    targets = chain.from_iterable(outcome.default_value(()) for outcome in read)
    for group in batched(targets, drawing.workers, strict=False):
        for outcome in chain.from_iterable(await gathered(*(target.render(renderer, frames, output, chosen.seed) for target in group))):
            yield outcome


def _square_frame(across: float, stated: Conditions, /, *, pixels: int, thickness: float | None, backdrop: float | None) -> Frame:
    slab, grid = (thickness, backdrop) if stated.light == Light.TRANSMITTED else (None, None)
    lengths = ((across, ""), (slab, "-thick"), (grid, "-to-grid"))
    setting = "-".join(f"{f'{meters:g}m' if meters >= 1.0 else f'{1000.0 * meters:g}mm'}{use}" for meters, use in lengths if meters is not None)
    return Frame.from_conditions(Side.CANDIDATE, copy.replace(stated, setting=setting, width=across, thickness=slab, backdrop=grid), (pixels, pixels))


def _resolve_targets(subject: Subject, /) -> Outcome[tuple[_DrawTarget, ...]]:
    def to_targets(held: Evidence | Mapping[str, Drawing], /) -> Outcome[tuple[_DrawTarget, ...]]:
        match held:
            case Evidence():
                return Error(Fault.of(Reason.OUTSIDE, "draw", subject.word, member="a design or a map set"))
            case drawings:
                return Ok(tuple(_DrawTarget(subject="-".join(filter(None, (subject.name, name))), drawing=drawing) for name, drawing in drawings.items()))

    return subject.source.load(subject.name).bind(to_targets)
