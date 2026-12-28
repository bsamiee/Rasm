"""A comparison before anything is drawn: what stands beside a subject, what both hold and what is left to draw of them."""

from collections.abc import Iterable, Mapping
from functools import partial
from itertools import starmap
from pathlib import Path

from expression import Error, Ok, Some
import msgspec

from rasm.mahak.comparisons.comparison import Comparison, named
from rasm.mahak.comparisons.measurements import measured
from rasm.mahak.comparisons.pictures import acquired
from rasm.mahak.rendering.drawings import Drawing
from rasm.mahak.rendering.shaders import Shaders
from rasm.mahak.rendering.surfaces import surfaced
from rasm.mahak.rendering.workers import drawing_code
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import Captures, Evidence
from rasm.mahak.subjects.catalog import Catalog, Subject
from rasm.mahak.subjects.designs import Design
from rasm.mahak.subjects.maps import Maps
from rasm.mahak.views.frames import Side
from rasm.mahak.views.lights import Light
from rasm.mahak.views.shots import View
from rasm.mahak.views.windows import planned, Window
from rasm.records.faults import completed, Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------


class Prepared(msgspec.Struct, frozen=True, kw_only=True):
    """Both sides of a comparison with every picture known by name: those captured, and those a machine is still to draw.

    `comparison` is what they will make, and `kept` the account its study already holds of it.
    """

    candidate: Subject
    reference: Subject | None
    comparison: Comparison
    captured: Mapping[Side, Evidence]
    drawings: Mapping[Side, tuple[Drawing, tuple[Window, ...]]]
    kept: Comparison | None = None

    @property
    def shown(self) -> Comparison:
        """The comparison as far as it is known."""
        return self.kept or self.comparison

    @property
    def lacking(self) -> tuple[str, ...]:
        """What a complete grade will still need of both sides."""
        sides = ((Side.CANDIDATE, self.candidate), (Side.REFERENCE, self.reference))
        return (*(f"{side} states no {', '.join(held.lacking)}" for side, held in sides if held is not None and held.lacking), *self.comparison.coverage.lacking)

    @property
    def whole(self) -> bool:
        """Whether every picture its study showed is on this machine, whichever drew it."""
        return self.kept is not None and all(Path(file).is_file() for file in self.kept.rasters.values())

    def completed(self, drawn: Iterable[Evidence], /) -> Outcome[Comparison]:
        """Puts drawn pictures in the place of planned ones, exposes and measures both sides, and keeps the account of it.

        Returns:
            The comparison as its study holds it. Pictures drawn again for an account that shows them all only take the place of files that are gone.
        """
        sides = dict(zip(self.drawings, drawn, strict=True))
        match self.kept:
            case None:
                return self.comparison.assembled({**self.captured, **sides}).bind(Comparison.exposed).map(measured).bind(Comparison.written)
            case kept:
                files = {frame.source: str(path) for evidence in sides.values() for frame, path in evidence.frames}
                return msgspec.structs.replace(kept, rasters={**kept.rasters, **files}).written()


# --- [OPERATIONS] -----------------------------------------------------------------------


def opposed(catalog: Catalog, subject: Subject, word: str | None, /) -> Outcome[tuple[Subject, Subject | None, Medium]]:
    """Finds what a subject stands beside, by a `word` for all or its own, and the medium of both, which one of them can state for the other."""

    def beside(reference: Subject | None, /) -> Outcome[tuple[Subject, Subject | None, Medium]]:
        match subject.medium, None if reference is None else reference.medium:
            case None, None:
                return Error(Fault.of(Reason.UNMET, subject.name, member=f"--medium, one of {', '.join(Medium)}"))
            case None, Medium() as medium:
                return msgspec.structs.replace(catalog, medium=medium).subject(subject.word).map(lambda own: (own, reference, medium))
            case Medium() as medium, other if other in {None, medium}:
                return Ok((subject, reference, medium))
            case medium, other:
                return Error(Fault.of(Reason.INVALID, subject.name, f"It is a {medium} and its reference a {other}"))

    return catalog.opposite(subject, word).bind(beside)


def prepared(
    candidate: Subject,
    reference: Subject | None,
    medium: Medium,
    source: Outcome[Shaders | None],
    /,
    *,
    study: str,
    home: Path,
    seed: int,
    thickness: float | None,
    views: frozenset[View],
    lights: frozenset[Light],
    pixels: int | None,
) -> Outcome[Prepared]:
    """Reads what both sides hold and plans what is left to draw, without drawing it.

    Args:
        candidate: The thing under study.
        reference: What it stands beside.
        medium: What both are graded as.
        source: The library that forms designs, or why there is none.
        study: Name of the study.
        home: Folder of the study.
        seed: Seed of every place shown.
        thickness: Meters light from behind crosses in both, ahead of what either states.
        views: Views to draw.
        lights: Lights to draw.
        pixels: Columns of a drawn still, in place of those of its view.

    Returns:
        Both sides, or the faults of a source that cannot be read or formed.
    """
    items = {side: item for side, item in ((Side.CANDIDATE, candidate), (Side.REFERENCE, reference)) if item is not None}
    crossed = next((own for own in (thickness, *(item.thickness for item in items.values())) if own is not None), None)

    def read(side: Side, item: Subject, /) -> Outcome[Evidence | Drawing]:
        match item.source:
            case Captures() as captures:
                return acquired(side, captures)
            case Design():
                return source.bind(lambda library: surfaced(item, library))
            case Maps():
                return surfaced(item, None)

    def held(sources: tuple[Evidence | Drawing, ...], /) -> Outcome[Prepared]:
        captured = {side: own for side, own in zip(items, sources, strict=True) if isinstance(own, Evidence)}
        surfaces = {side: own for side, own in zip(items, sources, strict=True) if isinstance(own, Drawing)}
        spans = tuple(drawing.bounds for drawing in surfaces.values() if drawing.bounds is not None)
        windows = partial(
            planned,
            lights=lights,
            bounds=(min(wide for wide, _ in spans), min(high for _, high in spans)) if spans else None,
            texel=max(drawing.texel for drawing in surfaces.values()) if len(surfaces) == len(Side) else 0.0,
            thickness=crossed,
            pixels=pixels,
            opposite=tuple(frame for evidence in captured.values() for frame, _ in evidence.frames),
        )
        drawings = {side: (drawing, tuple(map(partial(_foreseen, drawing), windows(side, tuple(view for view in medium.views if view in views), seed)))) for side, drawing in surfaces.items()}
        foreseen = {
            side: Evidence(frames=tuple((frame, Path()) for window in shown for frame in window.frames), identity=drawing.name, provenance=msgspec.structs.replace(drawing.provenance, revision=""))
            for side, (drawing, shown) in drawings.items()
        }
        stated = Comparison(
            subject=candidate.name,
            word=candidate.word,
            medium=medium,
            study=study,
            home=str(home),
            seed=seed,
            families=frozenset[str]().union(*(item.families for item in items.values())),
            thickness=crossed,
            anchor=candidate.anchor,
            missing=candidate.missing,
        )
        return stated.assembled({side: {**captured, **foreseen}[side] for side in items}).map(
            lambda comparison: Prepared(candidate=candidate, reference=reference, comparison=comparison, captured=captured, drawings=drawings, kept=_kept(comparison, captured))
        )

    return completed(starmap(read, items.items())).bind(held)


def _foreseen(drawing: Drawing, window: Window, /) -> Window:
    """Names the pictures of a window by what they will be drawn from, the same before they exist and on every machine that draws them."""
    name = named(drawing.name, drawing_code(), window)
    return msgspec.structs.replace(window, frames=tuple(msgspec.structs.replace(frame, source=f"{name}-{frame.match}") for frame in window.frames))


def _kept(comparison: Comparison, captured: Mapping[Side, Evidence], /) -> Comparison | None:
    """The account a study holds of a comparison where that shows all that is planned, under the names and the files of today."""
    match Comparison.account(comparison.folder).found():
        case Ok(Some(kept)) if {frame.file for frame in comparison.frames if not frame.crop} <= kept.pictures.keys():
            files = {frame.source: str(path) for evidence in captured.values() for frame, path in evidence.frames}
            return msgspec.structs.replace(kept, subject=comparison.subject, word=comparison.word, home=comparison.home, rasters={**kept.rasters, **files})
        case _:
            return None
