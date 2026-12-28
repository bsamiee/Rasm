"""A comparison before anything is drawn: what stands beside a subject, and what is left to draw of both."""

from collections.abc import Awaitable, Callable, Iterator, Mapping
import copy
from functools import partial
from itertools import chain, starmap
from pathlib import Path

from anyio import to_thread
from expression import Error, Ok
import msgspec

from rasm.mahak.comparisons.comparison import Comparison, named
from rasm.mahak.rendering.drawings import Drawing
from rasm.mahak.rendering.settings import formed, Selection
from rasm.mahak.rendering.shaders import Shaders
from rasm.mahak.rendering.workers import drawing_code, Renderer
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.catalog import Catalog, owned
from rasm.mahak.subjects.designs import Design
from rasm.mahak.subjects.sources import Evidence, Subject
from rasm.mahak.tasks import gathered
from rasm.mahak.views.frames import Conditions, Side
from rasm.mahak.views.shots import View
from rasm.mahak.views.windows import planned, Window
from rasm.records.faults import combined, completed, Fault, Outcome, Reason
from rasm.records.iterables import grouped

# --- [TYPES] ----------------------------------------------------------------------------


class Prepared(msgspec.Struct, frozen=True, kw_only=True):
    """A comparison with every picture known by name: those captured, those still to draw by the side and specimen of each piece, and what each side was read as."""

    comparison: Comparison
    captured: Mapping[Side, Evidence]
    drawings: Mapping[tuple[Side, str], tuple[Drawing, tuple[Window, ...]]]
    described: Mapping[Side, str]

    async def drawn(self, machine: Callable[[], Awaitable[Outcome[Renderer]]], /) -> Outcome[Comparison]:
        """Has the windows left drawn by a machine opened for the first one, puts them in the place of planned pictures, exposes and measures both sides, and keeps the account."""

        async def shown(drawing: Drawing, windows: tuple[Window, ...], /) -> Outcome[Evidence]:
            return await (await machine()).abind(lambda renderer: renderer.drawn(drawing, windows))

        def kept(drawn: tuple[Evidence, ...], /) -> Outcome[Comparison]:
            made = grouped(zip((side for side, _ in self.drawings), drawn, strict=True))
            sides = {side: Evidence.joined(made[side]) if side in made else self.captured[side] for side in self.described}
            return self.comparison.assembled(sides).bind(Comparison.exposed).map(Comparison.measured).bind(Comparison.written)

        evidence = completed(await gathered(*starmap(shown, self.drawings.values())))
        return await to_thread.run_sync(evidence.bind, kept)

    def resumed(self, held: Comparison, /) -> Comparison:
        """Takes up an account of the same thing under the names of today, its captured pictures where they lie now."""
        now, files = self.comparison, chain.from_iterable(evidence.rasters.items() for evidence in self.captured.values())
        origins = {**held.origins, **{side: now.origins[side] for side in self.captured}}
        return copy.replace(held, subject=now.subject, word=now.word, home=now.home, families=now.families, missing=now.missing, origins=origins, rasters={**held.rasters, **dict(files)})


# --- [OPERATIONS] -----------------------------------------------------------------------


def prepared(catalog: Catalog, subject: Subject, library: Outcome[Shaders], selection: Selection, /, *, study: str, home: Path, reference: str | None = None) -> Outcome[Prepared]:
    """Reads what a subject and its own reference, or the one named here, hold and plans what is left to draw. The comparison is named by what both sides are and by the settings, so that a later run finds its account."""

    def read(medium: Medium, subjects: Mapping[Side, Subject], lights: tuple[Conditions, ...], sources: tuple[Evidence | Mapping[str, Drawing], ...], /) -> Outcome[Prepared]:
        captured = {side: own for side, own in zip(subjects, sources, strict=True) if isinstance(own, Evidence)}
        surfaces = {side: own for side, own in zip(subjects, sources, strict=True) if not isinstance(own, Evidence)}
        crossed = next((own for own in (selection.thickness, *(item.thickness for item in subjects.values())) if own is not None), None)
        views, opposite = tuple(view for view in medium.views if view in (selection.view or View)), tuple(frame for evidence in captured.values() for frame, _ in evidence.frames)

        def windows(side: Side, name: str, drawing: Drawing, piece: tuple[int, int], /) -> Iterator[Window]:
            both = (drawing, *(other for own, held in surfaces.items() if own is not side for other in held.values()))
            spans = tuple(zip(*(own.bounds for own in both if own.bounds is not None), strict=True))
            bounds, texel = (min(spans[0]), min(spans[1])) if spans else None, max(own.texel for own in both) if len(both) > 1 else 0.0
            asked = planned(side, views, selection.seed, lights=lights, bounds=bounds, texel=texel, thickness=crossed, pixels=selection.pixels, opposite=opposite, piece=piece)
            for window in asked:
                known = named(drawing.name, drawing_code(), window)
                frames = (copy.replace(frame, source=f"{known}-{frame.match}", specimen=name or frame.specimen, estimated=drawing.estimated) for frame in window.frames)
                yield copy.replace(window, frames=tuple(frames))

        drawings = {(side, name): (own, tuple(windows(side, name, own, (at, len(held))))) for side, held in surfaces.items() for at, (name, own) in enumerate(held.items())}
        foreseen = grouped(
            (side, Evidence(frames=tuple((frame, Path()) for window in shown for frame in window.frames), identity=own.name, provenance=own.provenance)) for (side, _), (own, shown) in drawings.items()
        )
        stages = (stage for item in subjects.values() if isinstance(item.source, Design) for stage in item.source.document.stages)
        chains, finished = {str(stage["chain"]) for stage in stages if "chain" in stage}, library.map(lambda source: source.finished).default_value({})
        synonyms = {name.replace("_", " ") for name in chains}.union(*(finished[name].synonyms for name in chains & finished.keys()))
        shown = {side: (evidence.identity, tuple(frame for frame, _ in evidence.frames)) for side, evidence in captured.items()}
        made = {key: copy.replace(own.provenance, specimen="") if own.files and "-dirty" not in own.provenance.revision else own.name for key, (own, _) in drawings.items()}
        own = subjects[Side.CANDIDATE]
        comparison = Comparison(
            subject=own.name,
            word=own.word,
            medium=medium,
            study=study,
            home=str(home),
            digest=named(medium, selection.view, lights, selection.pixels, selection.seed, crossed, own.anchor, shown, tuple(made.items())),
            seed=selection.seed,
            families=frozenset(synonyms).union(*(item.families for item in subjects.values())),
            thickness=crossed,
            anchor=own.anchor,
            missing=own.missing,
        )
        described = {side: item.source.described(medium) for side, item in subjects.items()}
        return comparison.assembled({side: captured[side] if side in captured else Evidence.joined(foreseen[side]) for side in subjects}).map(
            lambda held: Prepared(comparison=held, captured=captured, drawings=drawings, described=described)
        )

    def opposed(beside: Mapping[Side, Subject], /) -> Outcome[Prepared]:
        """Goes on in the medium of both sides, which one can state for the other."""
        match tuple(dict.fromkeys(item.medium for item in (subject, *beside.values()) if item.medium is not None)):
            case (medium,):
                form = library.map(lambda source: partial(formed, source))
                own = Ok(subject) if subject.medium is medium else copy.replace(catalog, medium=medium).subject(subject.word)
                sides = own.map(lambda held: {Side.CANDIDATE: held, **beside})
                return sides.bind(lambda held: combined(selection.lights(catalog.cache), completed(item.source.shown(item.name, form) for item in held.values())).bind(partial(read, medium, held)))
            case ():
                asked = "; ".join(f"`{medium}` for {medium.lead.removeprefix('Judge ').partition(',')[0].rstrip('.')}" for medium in Medium)
                return Error(Fault.of(Reason.UNMET, subject.name, f"Name what both are graded as: {asked}", member="--medium"))
            case medium, *others:
                return Error(Fault.of(Reason.INVALID, subject.name, f"It is a {medium} and its reference a {others[0]}"))

    near = copy.replace(catalog, medium=subject.medium, width=subject.width or catalog.width)
    if reference is None and not subject.reference:
        return opposed({})
    other = near.subject(reference) if reference is not None else copy.replace(near, folder=subject.folder).subject(subject.reference).map_error(partial(owned, subject.name))
    return other.bind(lambda held: opposed({Side.REFERENCE: held}))
