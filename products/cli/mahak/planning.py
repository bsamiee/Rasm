"""Plan a study from captured evidence and the surface regions still to draw."""

from collections.abc import Awaitable, Callable, Iterator, Mapping
import copy
from functools import partial
from itertools import batched, chain
from pathlib import Path

from anyio import to_thread
from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.cli.tasks import gathered
from rasm.lighting_design.rigs.skies import PhotographedSky
from rasm.mahak.comparisons import Comparison
from rasm.mahak.options import Selection
from rasm.mahak.rendering.drawings import Drawing, MapSetDrawing
from rasm.mahak.rendering.workers import render_code_digest, Renderer
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import visit_frames
from rasm.mahak.subjects.catalog import Catalog, scope_faults
from rasm.mahak.subjects.designs import MaterialDesign
from rasm.mahak.subjects.sources import Evidence, Subject
from rasm.mahak.views.frames import Conditions, Factor, Frame, Side
from rasm.mahak.views.lights import Light
from rasm.mahak.views.regions import plan_regions, SurfaceRegion
from rasm.mahak.views.shots import View
from rasm.rasters.analysis.registration import Registration
from rasm.records.faults import combined, completed, Fault, keyed, Outcome, Reason
from rasm.records.hashes import content_hash
from rasm.records.iterables import grouped

# --- [TYPES] ----------------------------------------------------------------------------


class ComparisonPlan(msgspec.Struct, frozen=True, kw_only=True):
    """Captured frames already have files. A drawing has only its expected frames until rendered."""

    comparison: Comparison
    captured: Mapping[Side, Evidence]
    drawings: tuple[tuple[Side, Drawing, tuple[SurfaceRegion, ...]], ...]
    descriptions: Mapping[Side, str]

    @classmethod
    def for_subject(cls, catalog: Catalog, subject: Subject, selection: Selection, /, *, study: str, home: Path, reference: str | None = None) -> "Outcome[ComparisonPlan]":
        """An explicit reference takes precedence over the one beside the candidate."""

        def with_reference(beside: Mapping[Side, Subject], /) -> "Outcome[ComparisonPlan]":
            def load(medium: Medium, candidate: Subject, /) -> "Outcome[ComparisonPlan]":
                subjects = {Side.CANDIDATE: candidate, **beside}
                sources = keyed((side, item.source.load(item.name)) for side, item in subjects.items())
                return combined(selection.resolve_lights(catalog.cache), sources).bind(partial(cls._plan, study, home, selection, medium, subjects))

            match tuple(dict.fromkeys(item.medium for item in (subject, *beside.values()) if item.medium is not None)):
                case (medium,):
                    own = Ok(subject) if subject.medium is medium else copy.replace(catalog, medium=medium).resolve(subject.word)
                    return own.bind(partial(load, medium))
                case ():
                    asked = "; ".join(f"`{medium}` for {medium.lead.removeprefix('Judge ').partition(',')[0].rstrip('.')}" for medium in Medium)
                    return Error(Fault.of(Reason.UNMET, subject.name, f"Name what both are graded as: {asked}", member="--medium"))
                case mediums:
                    return Error(Fault.of(Reason.INVALID, subject.name, f"It is a {mediums[0]} and its reference a {mediums[1]}"))

        near = copy.replace(catalog, medium=subject.medium, width=subject.width or catalog.width)
        match reference, subject.reference:
            case str(word), _:
                return near.resolve(word).bind(lambda held: with_reference({Side.REFERENCE: held}))
            case _, "":
                return with_reference({})
            case _, own:
                return copy.replace(near, folder=subject.folder).resolve(own).map_error(partial(scope_faults, subject.name)).bind(lambda held: with_reference({Side.REFERENCE: held}))

    @classmethod
    def _plan(
        cls, study: str, home: Path, selection: Selection, medium: Medium, subjects: Mapping[Side, Subject], lights: tuple[Conditions, ...], sources: Mapping[Side, Evidence | Mapping[str, Drawing]], /
    ) -> "Outcome[ComparisonPlan]":
        thickness = next((own for own in (selection.thickness, *(item.thickness for item in subjects.values())) if own is not None), None)

        def fill_thickness(frame: Frame, /) -> Frame:
            lacks = thickness is not None and frame.light == Light.TRANSMITTED and Factor.THICKNESS in frame.unknown
            return copy.replace(frame, thickness=thickness, unknown=frame.unknown - {Factor.THICKNESS}) if lacks else frame

        captured = {side: copy.replace(own, frames=tuple((fill_thickness(frame), path) for frame, path in own.frames)) for side, own in sources.items() if isinstance(own, Evidence)}
        surfaces = {side: own for side, own in sources.items() if not isinstance(own, Evidence)}
        absent = frozenset(channel for held in surfaces.values() for drawing in held.values() if isinstance(drawing, MapSetDrawing) for channel in drawing.missing_channels)
        views, opposite = tuple(view for view in medium.views if view in (selection.view or View)), tuple(frame for evidence in captured.values() for frame, _ in evidence.frames)

        def regions(side: Side, name: str, drawing: Drawing, piece: tuple[int, int], /) -> Iterator[SurfaceRegion]:
            shown = (drawing, *(other for own, held in surfaces.items() if own is not side for other in held.values()))
            spans = tuple(zip(*(own.bounds for own in shown if own.bounds is not None), strict=True))
            bounds, texel = (min(spans[0]), min(spans[1])) if spans else None, max(own.texel for own in shown) if len(shown) > 1 else 0.0
            asked = plan_regions(side, views, selection.seed, lights=lights, bounds=bounds, texel=texel, thickness=thickness, pixels=selection.pixels, opposite=opposite, piece=piece)
            for region in asked:
                follows = content_digest(drawing.name, render_code_digest(), region)
                frames = tuple(
                    copy.replace(frame, source=f"{follows}-{frame.match_label}", specimen=frame.specimen if frame.crop else name or frame.specimen, estimated=drawing.estimated)
                    for frame in region.frames
                    if frame.channel not in absent
                )
                if frames:
                    yield copy.replace(region, frames=frames)

        drawings = tuple((side, drawing, tuple(regions(side, name, drawing, (at, len(variants))))) for side, variants in surfaces.items() for at, (name, drawing) in enumerate(variants.items()))
        synonyms = (name for item in subjects.values() if isinstance(item.source, MaterialDesign) for name in item.source.synonyms)
        own, described = subjects[Side.CANDIDATE], {side: item.source.describe(medium) for side, item in subjects.items()}
        comparison = Comparison(
            subject=own.name,
            word=own.word,
            medium=medium,
            study=study,
            home=str(home),
            seed=selection.seed,
            families=frozenset(synonyms).union(*(item.families for item in subjects.values())),
            thickness=thickness,
            anchor=own.anchor,
            missing=own.missing,
        )

        def identify(recorded: Mapping[Side, Evidence], held: Comparison, /) -> "ComparisonPlan":
            said = tuple((side, source, stated, (specimen, held.file_stems.get(source, ""))) for side, evidence in recorded.items() for source, specimen, stated in evidence.said)
            order = {name: at for at, name in enumerate(dict.fromkeys(chain.from_iterable(names for *_, names in said)))}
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
                for side, drawing, _ in drawings
            )
            taken = tuple((side, source, stated, tuple(order[name] for name in names)) for side, source, stated, names in said)
            digest = content_digest(held.medium, held.seed, held.thickness, held.anchor, held.reference_provenance.route.recorded, taken, made)
            return cls(comparison=copy.replace(held, digest=digest), captured=recorded, drawings=drawings, descriptions=described)

        def preview(recorded: Mapping[Side, Evidence], /) -> "Outcome[ComparisonPlan]":
            planned = (
                (side, Evidence(frames=tuple((frame, Path()) for region in regions for frame in region.frames), identity=drawing.name, provenance=drawing.provenance))
                for side, drawing, regions in drawings
            )
            return comparison.assemble(recorded, planned).map(partial(identify, recorded))

        if medium is Medium.FILM and len(captured) == len(Side):
            return comparison.assemble(captured).bind(lambda initial: _align_recordings(initial, captured)).bind(preview)
        return preview(captured)

    async def render(self, open_renderer: Callable[[], Awaitable[Outcome[Renderer]]], /) -> Outcome[Comparison]:
        """Renders pending regions, assembles both sides, matches exposure, measures textures, and saves."""

        async def render_drawing(drawing: Drawing, regions: tuple[SurfaceRegion, ...], /) -> Outcome[Evidence]:
            return await (await open_renderer()).abind(lambda renderer: renderer.render(drawing, regions))

        def finish(rendered: tuple[Evidence, ...], /) -> Outcome[Comparison]:
            made = zip((side for side, _, _ in self.drawings), rendered, strict=True)
            return self.comparison.assemble(self.captured, made).bind(Comparison.match_exposure).map(Comparison.measure_textures).bind(Comparison.save)

        evidence = completed(await gathered(*(render_drawing(drawing, regions) for _, drawing, regions in self.drawings)))
        return await to_thread.run_sync(evidence.bind, finish)

    def resume_from(self, stored: Comparison, /) -> Comparison:
        """Adopts a previously saved comparison under current names and local captured raster paths."""
        now, files = self.comparison, chain.from_iterable(evidence.rasters.items() for evidence in self.captured.values())
        origins = {**stored.origins, **{side: now.origins[side] for side in self.captured}}
        return copy.replace(stored, subject=now.subject, word=now.word, home=now.home, families=now.families, missing=now.missing, origins=origins, rasters={**stored.rasters, **dict(files)})


# --- [OPERATIONS] -----------------------------------------------------------------------


def content_digest(*values: object) -> str:
    """Stable hex digest over `values`, rounding floats to 9 significant digits across math libraries."""
    plain = msgspec.json.Decoder(float_hook=lambda text: f"{float(text):.9g}").decode(msgspec.json.encode(values, order="deterministic"))
    return content_hash(Comparison, plain).hex()


def _align_recordings(comparison: Comparison, recorded: Mapping[Side, Evidence], /) -> Outcome[Mapping[Side, Evidence]]:
    tracks = grouped(((own.source_key, other.source_key), (own, other)) for own, other in comparison.matching.pairs if not own.crop)
    chosen = tuple(pair for held in tracks.values() for pair in held[:: len(held) // 5 + 1])
    whole = {(side, frame.source_key): frame.size for side, evidence in recorded.items() for frame, _ in evidence.frames}

    def overlap_crops(pairs: tuple[tuple[Frame, Frame], ...], registrations: tuple[Registration, ...], /) -> Iterator[tuple[tuple[Side, tuple[object, ...]], tuple[int, int, int, int]]]:
        scale, right, down, agreement = numpy.median([(item.scale, *item.shift, item.agreement) for item in registrations], 0).tolist()
        if not (agreement >= 0.6 and max(abs(scale - 1.0), abs(right), abs(down)) > 0.005):
            return
        found = Registration(scale=scale, shift=(right, down), agreement=agreement)
        left, top, width, height = numpy.array([frame.source_bounds for frame in pairs[0]]).T
        middles = numpy.stack((left + width / 2.0, top + height / 2.0), 1)
        ends = (numpy.array(((0.0, 0.0), whole[frame.side, frame.source_key])) for frame in pairs[0])
        spans = found.overlap(*((corners - middle) / across for corners, middle, across in zip(ends, middles, width, strict=True)))
        for frame, span, middle, across in zip(pairs[0], spans, middles, width, strict=True):
            x, y, right, down = map(int, numpy.rint(span * across + middle).flat)
            yield (frame.side, frame.source_key), (x, y, right - x, down - y)

    def apply_alignment(planes: tuple[NDArray[numpy.float64], ...], /) -> Mapping[Side, Evidence]:
        laid = grouped(((own.source_key, other.source_key), Registration.of(*pair)) for (own, other), pair in zip(chosen, batched(planes, 2, strict=True), strict=True))

        kept = dict(chain.from_iterable(overlap_crops(tracks[key], registrations) for key, registrations in laid.items()))

        def crop_frame(side: Side, frame: Frame, /) -> Frame:
            x, y, across, down = kept.get((side, frame.source_key), (0, 0, *frame.size))
            return frame if (across, down) == frame.size else frame.cropped((x, y, across, down), (across, down))

        return {side: copy.replace(own, frames=tuple((crop_frame(side, frame), path) for frame, path in own.frames)) for side, own in recorded.items()}

    return visit_frames(((frame.reduced(512.0 / min(frame.size)), comparison.source_path(frame)) for pair in chosen for frame in pair), lambda _, codes: Ok(codes.mean(-1))).map(apply_alignment)
