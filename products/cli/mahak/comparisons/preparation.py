"""A comparison before anything is drawn: what stands beside a subject, and what is left to draw of both."""

from collections.abc import Awaitable, Callable, Iterable, Iterator, Mapping
import copy
from functools import partial
from itertools import batched, chain, starmap
from pathlib import Path
from typing import Final

from anyio import to_thread
from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.lighting_design.rigs.skies import PhotographedSky
from rasm.mahak.comparisons.comparison import Comparison, named
from rasm.mahak.rendering.drawings import Drawing
from rasm.mahak.rendering.settings import formed, Selection
from rasm.mahak.rendering.shaders import Shaders
from rasm.mahak.rendering.workers import drawing_code, Renderer
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import visited
from rasm.mahak.subjects.catalog import Catalog, owned
from rasm.mahak.subjects.designs import Design
from rasm.mahak.subjects.sources import Evidence, Subject
from rasm.mahak.tasks import gathered
from rasm.mahak.views.frames import Conditions, Factor, Frame, Side
from rasm.mahak.views.lights import Light
from rasm.mahak.views.shots import View
from rasm.mahak.views.windows import planned, Window
from rasm.rasters.analysis.registration import Registration
from rasm.records.faults import combined, completed, Fault, Outcome, Reason
from rasm.records.iterables import grouped

# --- [VALUES] ---------------------------------------------------------------------------

AGREEING: Final = 0.6
APART: Final = 0.005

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
            made = zip((side for side, _ in self.drawings), drawn, strict=True)
            return self.comparison.assembled(both(self.captured, made)).bind(Comparison.exposed).map(Comparison.measured).bind(Comparison.written)

        evidence = completed(await gathered(*starmap(shown, self.drawings.values())))
        return await to_thread.run_sync(evidence.bind, kept)

    def resumed(self, held: Comparison, /) -> Comparison:
        """Takes up an account of the same thing under the names of today, its captured pictures where they lie now."""
        now, files = self.comparison, chain.from_iterable(evidence.rasters.items() for evidence in self.captured.values())
        origins = {**held.origins, **{side: now.origins[side] for side in self.captured}}
        return copy.replace(held, subject=now.subject, word=now.word, home=now.home, families=now.families, missing=now.missing, origins=origins, rasters={**held.rasters, **dict(files)})


# --- [OPERATIONS] -----------------------------------------------------------------------


def both(captured: Mapping[Side, Evidence], made: Iterable[tuple[Side, Evidence]], /) -> Mapping[Side, Evidence]:
    """Stands the pictures of a captured side beside those of one made of pieces, the candidate first."""
    sides = {**captured, **{side: Evidence.joined(pieces) for side, pieces in grouped(made).items()}}
    return {side: sides[side] for side in Side if side in sides}


def framed_alike(comparison: Comparison, recorded: Mapping[Side, Evidence], /) -> Outcome[Mapping[Side, Evidence]]:
    """Cuts two recordings of one film to the part of its picture both hold, as each scanner frames it its own way.

    One cut serves every moment of a clip, so the weave of a gate stays.

    Returns:
        Both sides, recordings of other pictures and those that lie over each other already as they were, or the fault of a picture nothing reads.
    """
    tracks = grouped(((own.source, other.source), (own, other)) for own, other in comparison.matching.pairs if not own.crop)
    chosen = tuple(pair for held in tracks.values() for pair in held[:: len(held) // 5 + 1])
    whole = {frame.source: (frame.columns, frame.rows) for evidence in recorded.values() for frame, _ in evidence.frames}

    def small(frame: Frame, /) -> Frame:
        share = min(1.0, 512.0 / min(frame.columns, frame.rows))
        return frame.cut((0.0, 0.0, frame.columns, frame.rows), (round(frame.columns * share), round(frame.rows * share)))

    def parts(pairs: tuple[tuple[Frame, Frame], ...], found: Registration, /) -> Iterator[tuple[str, tuple[int, int, int, int]]]:
        """Names what each source of a track keeps by its left, top, width and height in pixels."""
        left, top, width, height = numpy.array([frame.native for frame in pairs[0]]).T
        middles = numpy.stack((left + width / 2.0, top + height / 2.0), 1)
        ends = (numpy.array(((0.0, 0.0), whole[frame.source])) for frame in pairs[0])
        spans = found.overlap(*((corners - middle) / across for corners, middle, across in zip(ends, middles, width, strict=True)))
        for frame, span, middle, across in zip(pairs[0], spans, middles, width, strict=True):
            (x, y), (right, down) = numpy.rint(span * across + middle).astype(int).tolist()
            yield frame.source, (x, y, right - x, down - y)

    def cut(planes: tuple[NDArray[numpy.float64], ...], /) -> Mapping[Side, Evidence]:
        laid = grouped(((own.source, other.source), Registration.of(*pair)) for (own, other), pair in zip(chosen, batched(planes, 2, strict=True), strict=True))
        middle = {track: numpy.median([(held.scale, *held.shift, held.agreement) for held in found], 0).tolist() for track, found in laid.items()}
        found = {track: Registration(scale=scale, shift=(right, down), agreement=agreement) for track, (scale, right, down, agreement) in middle.items()}
        framed = {track: held for track, held in found.items() if held.agreement >= AGREEING and max(abs(held.scale - 1.0), *map(abs, held.shift)) > APART}
        kept = dict(chain.from_iterable(parts(tracks[track], held) for track, held in framed.items()))

        def shown(frame: Frame, /) -> Frame:
            x, y, across, down = kept[frame.source]
            return frame.cut((x, y, across, down), (across, down))

        return {side: copy.replace(own, frames=tuple((shown(frame) if frame.source in kept else frame, path) for frame, path in own.frames)) for side, own in recorded.items()}

    return visited(((small(frame), comparison.source(frame)) for pair in chosen for frame in pair), lambda _, codes: Ok(codes.mean(-1))).map(cut)


def prepared(catalog: Catalog, subject: Subject, library: Outcome[Shaders], selection: Selection, /, *, study: str, home: Path, reference: str | None = None) -> Outcome[Prepared]:
    """Reads what a subject and its own reference, or the one named here, hold and plans what is left to draw.

    Returns:
        A comparison named by what both sides are and what is said of them, pictures by their content, designs by what they state at one revision and map sets by their maps, so that a later run finds its account. What Mahak's own code makes of that and what files are called play no part.
    """

    def read(medium: Medium, subjects: Mapping[Side, Subject], lights: tuple[Conditions, ...], sources: tuple[Evidence | Mapping[str, Drawing], ...], /) -> Outcome[Prepared]:
        crossed = next((own for own in (selection.thickness, *(item.thickness for item in subjects.values())) if own is not None), None)

        def behind(frame: Frame, /) -> Frame:
            """Takes the thickness both sides share for a picture lit from behind that states none."""
            lacks = crossed is not None and frame.light == Light.TRANSMITTED and Factor.THICKNESS in frame.unknown
            return copy.replace(frame, thickness=crossed, unknown=frame.unknown - {Factor.THICKNESS}) if lacks else frame

        captured = {side: copy.replace(own, frames=tuple((behind(frame), path) for frame, path in own.frames)) for side, own in zip(subjects, sources, strict=True) if isinstance(own, Evidence)}
        surfaces = {side: own for side, own in zip(subjects, sources, strict=True) if not isinstance(own, Evidence)}
        views, opposite = tuple(view for view in medium.views if view in (selection.view or View)), tuple(frame for evidence in captured.values() for frame, _ in evidence.frames)

        def windows(side: Side, name: str, drawing: Drawing, piece: tuple[int, int], /) -> Iterator[Window]:
            shown = (drawing, *(other for own, held in surfaces.items() if own is not side for other in held.values()))
            spans = tuple(zip(*(own.bounds for own in shown if own.bounds is not None), strict=True))
            bounds, texel = (min(spans[0]), min(spans[1])) if spans else None, max(own.texel for own in shown) if len(shown) > 1 else 0.0
            asked = planned(side, views, selection.seed, lights=lights, bounds=bounds, texel=texel, thickness=crossed, pixels=selection.pixels, opposite=opposite, piece=piece)
            for window in asked:
                follows = named(drawing.name, drawing_code(), window)
                frames = (copy.replace(frame, source=f"{follows}-{frame.match}", specimen=name or frame.specimen, estimated=drawing.estimated) for frame in window.frames)
                yield copy.replace(window, frames=tuple(frames))

        drawings = {(side, name): (own, tuple(windows(side, name, own, (at, len(held))))) for side, held in surfaces.items() for at, (name, own) in enumerate(held.items())}
        foreseen = tuple(
            (side, Evidence(frames=tuple((frame, Path()) for window in shown for frame in window.frames), identity=own.name, provenance=own.provenance)) for (side, _), (own, shown) in drawings.items()
        )
        stages = (stage for item in subjects.values() if isinstance(item.source, Design) for stage in item.source.document.stages)
        chains, finished = {str(stage["chain"]) for stage in stages if "chain" in stage}, library.map(lambda source: source.finished).default_value({})
        synonyms = {name.replace("_", " ") for name in chains}.union(*(finished[name].synonyms for name in chains & finished.keys()))
        own, described = subjects[Side.CANDIDATE], {side: item.source.described(medium) for side, item in subjects.items()}

        def known(captured: Mapping[Side, Evidence], held: Comparison, /) -> Prepared:
            """Names the comparison. A name of a file or a specimen counts by where it comes again alone, as that decides what stands beside what and what is one sample."""
            said = tuple((side, source, stated, (specimen, held.called.get(source, ""))) for side, evidence in captured.items() for source, specimen, stated in evidence.said)
            order = tuple(dict.fromkeys(chain.from_iterable(names for *_, names in said)))
            skies = tuple((light.light, *(sky.file for sky in (light.lighting.sky,) if isinstance(sky, PhotographedSky))) for light in lights)
            made = tuple(
                (
                    side,
                    copy.replace(drawing.provenance, specimen="") if drawing.files and "-dirty" not in drawing.provenance.revision else drawing.name,
                    drawing.estimated,
                    selection.view,
                    skies,
                    selection.pixels,
                )
                for (side, _), (drawing, _) in drawings.items()
            )
            taken = tuple((side, source, stated, tuple(map(order.index, names))) for side, source, stated, names in said)
            digest = named(medium, selection.seed, crossed, own.anchor, held.real_reference, taken, made)
            return Prepared(comparison=copy.replace(held, digest=digest), captured=captured, drawings=drawings, described=described)

        comparison = Comparison(
            subject=own.name,
            word=own.word,
            medium=medium,
            study=study,
            home=str(home),
            seed=selection.seed,
            families=frozenset(synonyms).union(*(item.families for item in subjects.values())),
            thickness=crossed,
            anchor=own.anchor,
            missing=own.missing,
        )
        seen = comparison.assembled(both(captured, foreseen)).bind(lambda held: framed_alike(held, captured)) if medium is Medium.FILM and len(captured) == len(Side) else Ok(captured)
        return seen.bind(lambda own: comparison.assembled(both(own, foreseen)).map(partial(known, own)))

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
            case mediums:
                return Error(Fault.of(Reason.INVALID, subject.name, f"It is a {mediums[0]} and its reference a {mediums[1]}"))

    near = copy.replace(catalog, medium=subject.medium, width=subject.width or catalog.width)
    match reference, subject.reference:
        case str(word), _:
            other = near.subject(word)
        case _, "":
            return opposed({})
        case _, own:
            other = copy.replace(near, folder=subject.folder).subject(own).map_error(partial(owned, subject.name))
    return other.bind(lambda held: opposed({Side.REFERENCE: held}))
