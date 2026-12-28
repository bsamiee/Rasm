"""A comparison before anything is drawn: what stands beside a subject, what both hold and what is left to draw of them."""

from collections.abc import Iterable, Iterator, Mapping
import copy
from functools import partial
from pathlib import Path

from expression import Error, Ok
import msgspec

from rasm.mahak.comparisons.comparison import Comparison, named
from rasm.mahak.comparisons.measurements import measured
from rasm.mahak.rendering.drawings import Drawing
from rasm.mahak.rendering.settings import formed, Selection
from rasm.mahak.rendering.shaders import Shaders
from rasm.mahak.rendering.workers import drawing_code
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.catalog import Catalog, owned
from rasm.mahak.subjects.designs import Design
from rasm.mahak.subjects.sources import Evidence, Subject
from rasm.mahak.views.frames import Conditions, Side
from rasm.mahak.views.shots import View
from rasm.mahak.views.windows import planned, Window
from rasm.records.faults import combined, completed, Fault, Outcome, Reason
from rasm.records.iterables import grouped

# --- [TYPES] ----------------------------------------------------------------------------


class Prepared(msgspec.Struct, frozen=True, kw_only=True):
    """A comparison with every picture known by name, those captured and those a machine is still to draw, and what each side was read as.

    A side made of several pieces has a drawing for each, by the name of its specimen.
    """

    comparison: Comparison
    captured: Mapping[Side, Evidence]
    drawings: Mapping[tuple[Side, str], tuple[Drawing, tuple[Window, ...]]]
    described: Mapping[Side, str]

    @property
    def lacking(self) -> tuple[str, ...]:
        """What a complete grade will still need of both sides."""
        return *self.comparison.unsaid, *self.comparison.lacking

    def completed(self, drawn: Iterable[Evidence], /) -> Outcome[Comparison]:
        """Puts drawn pictures in the place of planned ones, in the order of the drawings, exposes and measures both sides, and keeps the account of it."""
        made = grouped(zip((side for side, _ in self.drawings), drawn, strict=True))
        sides = {side: Evidence.joined(made[side]) if side in made else self.captured[side] for side in self.described}
        return self.comparison.assembled(sides).bind(Comparison.exposed).map(measured).bind(Comparison.written)

    def resumed(self, held: Comparison, /) -> Comparison:
        """Takes up the account a study holds of the same thing under the names of today, its captured pictures where they lie now."""
        now = self.comparison
        return copy.replace(
            held,
            subject=now.subject,
            word=now.word,
            home=now.home,
            families=now.families,
            missing=now.missing,
            origins={**held.origins, **{side: now.origins[side] for side in self.captured}},
            rasters={**held.rasters, **{source: file for evidence in self.captured.values() for source, file in evidence.rasters.items()}},
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def prepared(catalog: Catalog, subject: Subject, library: Outcome[Shaders], selection: Selection, /, *, study: str, home: Path, reference: str | None = None) -> Outcome[Prepared]:
    """Reads what a subject and the thing beside it hold and plans what is left to draw, without drawing it.

    The comparison is named by what both sides are and by the settings, whatever plans or draws them, so that a later
    run finds its account.

    Args:
        catalog: What reads the word of the thing beside it.
        subject: The thing under study.
        library: The library that forms designs, or why there is none.
        selection: What is drawn. Its thickness goes ahead of what either side states.
        study: Name of the study.
        home: Folder of the study.
        reference: What it stands beside, in place of what it names itself.

    Returns:
        Both sides, or the faults of a source that cannot be read or formed, or of a medium nobody states.
    """

    def read(medium: Medium, subjects: Mapping[Side, Subject], lights: tuple[Conditions, ...], sources: tuple[Evidence | Mapping[str, Drawing], ...], /) -> Outcome[Prepared]:
        sides = tuple(zip(subjects, sources, strict=True))
        captured = {side: own for side, own in sides if isinstance(own, Evidence)}
        surfaces = {side: own for side, own in sides if not isinstance(own, Evidence)}
        crossed = next((own for own in (selection.thickness, *(item.thickness for item in subjects.values())) if own is not None), None)

        def windows(side: Side, at: int, name: str, drawing: Drawing, /) -> Iterator[Window]:
            """Plans the windows of one piece, their pictures named by what they will be drawn from, the same before they exist and on every machine that draws them."""
            beside = tuple(other for own, others in surfaces.items() if own is not side for other in others.values())
            spans = tuple(zip(*(other.bounds for other in (drawing, *beside) if other.bounds is not None), strict=True))
            for window in planned(
                side,
                tuple(view for view in medium.views if view in (selection.view or View)),
                selection.seed,
                lights=lights,
                bounds=(min(spans[0]), min(spans[1])) if spans else None,
                texel=max(other.texel for other in (drawing, *beside)) if beside else 0.0,
                thickness=crossed,
                pixels=selection.pixels,
                opposite=tuple(frame for evidence in captured.values() for frame, _ in evidence.frames),
                piece=(at, len(surfaces[side])),
            ):
                known = named(drawing.name, drawing_code(), window)
                frames = (copy.replace(frame, source=f"{known}-{frame.match}", specimen=name or frame.specimen, estimated=drawing.estimated) for frame in window.frames)
                yield copy.replace(window, frames=tuple(frames))

        drawings = {(side, name): (drawing, tuple(windows(side, at, name, drawing))) for side, own in surfaces.items() for at, (name, drawing) in enumerate(own.items())}
        foreseen = grouped(
            (side, Evidence(frames=tuple((frame, Path()) for window in shown for frame in window.frames), identity=drawing.name, provenance=drawing.provenance))
            for (side, _), (drawing, shown) in drawings.items()
        )
        candidate = subjects[Side.CANDIDATE]
        stated = selection.view, lights, selection.pixels, selection.seed, crossed
        comparison = Comparison(
            subject=candidate.name,
            word=candidate.word,
            medium=medium,
            study=study,
            home=str(home),
            digest=named(medium, stated, candidate.anchor, {side: _known(own) for side, own in sides}),
            seed=selection.seed,
            families=frozenset[str]().union(*(item.families for item in subjects.values()), library.map(partial(_materials, subjects.values())).default_value(())),
            thickness=crossed,
            anchor=candidate.anchor,
            missing=candidate.missing,
        )
        described = {side: item.source.described(medium) for side, item in subjects.items()}
        return comparison.assembled({side: captured[side] if side in captured else Evidence.joined(foreseen[side]) for side in subjects}).map(
            lambda held: Prepared(comparison=held, captured=captured, drawings=drawings, described=described)
        )

    def shown(medium: Medium, subjects: Mapping[Side, Subject], /) -> Outcome[Prepared]:
        form = library.map(lambda source: partial(formed, source))
        sources = completed(item.source.shown(item.name, form) for item in subjects.values())
        return combined(selection.lights(catalog.cache), sources).bind(partial(read, medium, subjects))

    return _opposed(catalog, subject, reference).bind(lambda held: shown(*held))


def _opposed(catalog: Catalog, subject: Subject, word: str | None, /) -> Outcome[tuple[Medium, Mapping[Side, Subject]]]:
    """Finds what a subject stands beside, by a `word` for all or its own, and the medium of both, which one of them can state for the other."""
    near = copy.replace(catalog, medium=subject.medium, width=subject.width or catalog.width)

    def settled(beside: Mapping[Side, Subject], /) -> Outcome[tuple[Medium, Mapping[Side, Subject]]]:
        match tuple(dict.fromkeys(medium for item in (subject, *beside.values()) if (medium := item.medium) is not None)):
            case (medium,):
                own = Ok(subject) if subject.medium is medium else copy.replace(catalog, medium=medium).subject(subject.word)
                return own.map(lambda held: (medium, {Side.CANDIDATE: held, **beside}))
            case ():
                asked = "; ".join(f"`{medium}` for {medium.lead.removeprefix('Judge ').partition(',')[0].rstrip('.')}" for medium in Medium)
                return Error(Fault.of(Reason.UNMET, subject.name, f"Name what both are graded as: {asked}", member="--medium"))
            case medium, *others:
                return Error(Fault.of(Reason.INVALID, subject.name, f"It is a {medium} and its reference a {others[0]}"))

    match word, subject.reference:
        case None, "":
            return settled({})
        case None, own:
            read = copy.replace(near, folder=subject.folder).subject(own).map_error(partial(owned, subject.name))
        case str(), _:
            read = near.subject(word)
    return read.bind(lambda other: settled({Side.REFERENCE: other}))


def _known(source: Evidence | Mapping[str, Drawing], /) -> object:
    """What a side is, however it is planned: its pictures as stated, or each design at a commit of the native library and any other surface by all its pixels follow from."""
    match source:
        case Evidence():
            return source.identity, tuple(frame for frame, _ in source.frames)
        case drawings:
            return {name: copy.replace(own.provenance, specimen="") if own.files and "-dirty" not in own.provenance.revision else own.name for name, own in drawings.items()}


def _materials(subjects: Iterable[Subject], source: Shaders, /) -> Iterable[str]:
    """Words people have for the finished materials some designs are made of, their own names first."""
    chains = dict.fromkeys(str(stage["chain"]) for item in subjects if isinstance(item.source, Design) for stage in item.source.document.stages if "chain" in stage)
    for name in chains:
        yield name.replace("_", " ")
        yield from source.finished[name].synonyms if name in source.finished else ()
