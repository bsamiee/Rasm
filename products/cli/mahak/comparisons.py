"""Comparisons: pairing, trial construction, exposure matching, texture measurement, and preparation."""

from collections.abc import Awaitable, Callable, Iterable, Iterator, Mapping
import copy
from enum import auto, StrEnum
from functools import cached_property, partial, reduce
from itertools import batched, chain, combinations, islice, starmap
import math
from pathlib import Path
from typing import Final, Self

from anyio import to_thread
from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.cli.tasks import gathered
from rasm.lighting_design.rigs.skies import PhotographedSky
from rasm.mahak.options import Selection
from rasm.mahak.rendering.drawings import Drawing, MapSetDrawing
from rasm.mahak.rendering.workers import render_code_digest, Renderer
from rasm.mahak.rubric.attributes import CONTEST_PAIRS, MAX_TRIALS
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import read_frame, visit_frames
from rasm.mahak.subjects.catalog import Catalog, scope_faults
from rasm.mahak.subjects.designs import MaterialDesign
from rasm.mahak.subjects.sources import Anchor, Evidence, Provenance, Subject
from rasm.mahak.views.frames import Conditions, Factor, Frame, Side
from rasm.mahak.views.lights import Light
from rasm.mahak.views.matching import align_frame_pair, Coverage, crop_view_alike, group_tracks, Matching, sample_clip_frames
from rasm.mahak.views.regions import plan_regions, SurfaceRegion
from rasm.mahak.views.shots import Channel, CROP_SIZE, View, WHOLE_SIZE
from rasm.rasters.analysis.registration import Registration
from rasm.rasters.analysis.texture import Measure, relative_differences, Texture
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, srgb_eotf
from rasm.records.faults import combined, completed, Fault, keyed, Outcome, Reason
from rasm.records.files import read_with, RecordFile
from rasm.records.hashes import content_hash
from rasm.records.iterables import grouped

# --- [VALUES] ---------------------------------------------------------------------------

_MEASURE_LABELS: Final[Mapping[Measure, tuple[str, str]]] = {
    Measure.PALETTE: ("another palette", "another palette"),
    Measure.TONE_RANGE: ("light and dark too far apart", "light and dark too close"),
    Measure.CONTRAST: ("too busy", "too even"),
    Measure.EDGES: ("edges too sharp", "edges too soft"),
    Measure.DIRECTION: ("runs one way too much", "runs one way too little"),
    Measure.REPETITION: ("repeats too much", "repeats too little"),
    Measure.GLOSS_LEVEL: ("too matte", "too shiny"),
    Measure.GLOSS_VARIATION: ("gloss too uneven", "gloss too even"),
    Measure.GLOSS_FOLLOWS_COLOR: ("gloss follows color", "gloss ignores color"),
    Measure.RELIEF_SCALE: ("relief too fine", "relief too coarse"),
    Measure.RELIEF_SHAPE: ("relief stands out too much", "relief sinks in too much"),
    Measure.RELIEF_FOLLOWS_COLOR: ("relief follows color", "relief ignores color"),
}

# --- [TYPES] ----------------------------------------------------------------------------


class Position(StrEnum):
    """Anonymous presentation slot in a side-by-side pair."""

    LEFT = auto()
    RIGHT = auto()


class Role(StrEnum):
    """Experimental role of a pair shown to a judge."""

    TEST = auto()
    SWAPPED = auto()
    REFERENCE = auto()
    DEGRADED = auto()


class Pair(msgspec.Struct, frozen=True, kw_only=True):
    """Anonymous trial identified by `file`, recording both slots, the candidate slot, and its swapped twin."""

    file: str = ""
    role: Role
    left: str
    right: str
    made: Position | None = None
    twin: str = ""

    @classmethod
    def both_orders(cls, role: Role, candidate: Frame, other: Frame, /) -> tuple[Self, Self]:
        """Returns both left-right presentations of `candidate` beside `other`."""
        return cls(role=role, left=candidate.file, right=other.file, made=Position.LEFT), cls(role=role, left=other.file, right=candidate.file, made=Position.RIGHT)


class Compared(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """Comparison summary carried forward into grades: identity, provenance, texture distances, and readings."""

    subject: str
    word: str = ""
    medium: Medium
    study: str
    seed: int = 0
    digest: str = ""
    origins: Mapping[Side, Provenance] = {}
    sources: Mapping[Side, str] = {}
    anchor: Anchor | None = None
    measures: Mapping[str, float] = {}
    readings: Mapping[str, str] = {}


class Comparison(Compared, frozen=True, kw_only=True, dict=True):
    """Matched views, control frames, randomized trials, measurements, and raster index for one subject."""

    home: str = ""
    families: frozenset[str] = frozenset()
    thickness: float | None = None
    matching: Matching = Matching()
    singles: tuple[Frame, ...] = ()
    controls: tuple[Frame, ...] = ()
    pairs: tuple[Pair, ...] = ()
    faults: tuple[str, ...] = ()
    motion: Mapping[str, float] = {}
    statistics: Mapping[str, float] = {}
    missing: str = ""
    omitted: tuple[str, ...] = ()
    rasters: Mapping[str, str] = {}

    @property
    def folder(self) -> Path:
        """Directory under the study storing this comparison and its defect crops."""
        return Path(self.home) / "comparisons" / self.digest[:8]

    @cached_property
    def coverage(self) -> Coverage:
        """Attribute coverage and gaps across matched pairs."""
        return Coverage.of(self.medium, self.matching, self.file_stems)

    @cached_property
    def file_stems(self) -> Mapping[str, str]:
        """Source file stem per source id, omitting undrawn entries."""
        return {source: name for source, file in self.rasters.items() if (name := Path(file).name.partition(".")[0])}

    @cached_property
    def pair_labels(self) -> tuple[str, ...]:
        """Human-readable `left beside right` descriptions for non-crop pairs involving captured files."""
        whole = {own.source_key: (own, other) for own, other in reversed(self.matching.pairs) if not own.crop}
        return tuple(" beside ".join(self.file_stems.get(frame.source, "a drawing") for frame in pair) for pair in reversed(whole.values()) if any(frame.source in self.file_stems for frame in pair))

    @property
    def missing_requirements(self) -> tuple[str, ...]:
        """Requirements still unmet for a complete grade; calibration anchors make no claim."""
        if self.anchor is not None:
            return self.omitted
        (least, _), apart = self.sample_limits, ", unless each shows a piece of its own, as `#pieces` behind a folder says" if len(self.pair_labels) > self.independent_samples else ""
        few = (f"{self.independent_samples} of the {least} independent samples a claim takes{apart}",) if self.pairs and self.independent_samples < least else ()
        shown = self.coverage.lacking if Side.REFERENCE in self.origins else ("a reference named by path or library title with `--reference`",)
        return (*shown, *few, *filter(None, (self.missing,)), *self.omitted)

    @property
    def reference_provenance(self) -> Provenance:
        """Provenance of the reference side, or an empty provenance when absent."""
        return self.origins.get(Side.REFERENCE, Provenance())

    @property
    def sample_limits(self) -> tuple[int, int]:
        """Minimum independent samples required and maximum test pairs shown."""
        return (5, MAX_TRIALS) if self.reference_provenance.route.recorded else (CONTEST_PAIRS, CONTEST_PAIRS)

    @cached_property
    def views(self) -> tuple[tuple[Frame, ...], ...]:
        """Matched frame pairs masked to mutual facts, or single candidate frames when unreferenced."""
        return tuple((own.masked_by(other), other.masked_by(own)) for own, other in self.matching.pairs) or tuple((frame,) for frame in self.singles)

    @cached_property
    def frames(self) -> tuple[Frame, ...]:
        """Every frame presented to judges, including reference control crops."""
        return tuple(chain(chain.from_iterable(self.views), self.controls))

    @cached_property
    def pictures(self) -> Mapping[str, Frame]:
        """Lookup from picture filename to its `Frame`."""
        return {frame.file: frame for frame in self.frames}

    @cached_property
    def independent_samples(self) -> int:
        """Count of test pairs introducing disjoint specimens on both sides."""
        tests = (frozenset((self.pictures[file].side, self.pictures[file].specimen) for file in (pair.left, pair.right)) for pair in self.pairs if pair.role is Role.TEST)
        fresh = reduce(lambda held, shown: held if held & shown else held | shown, tests, frozenset[tuple[Side, str]]())
        return len(fresh) // len(Side)

    def source_path(self, frame: Frame, /) -> Path:
        """Resolved raster file path backing `frame`."""
        return Path(self.rasters[frame.source])

    def rng(self, purpose: str, /) -> numpy.random.Generator:
        """Deterministic random stream keyed by study, seed, candidate identity, and `purpose`."""
        return numpy.random.default_rng(int.from_bytes(content_hash(Comparison, self.study, self.seed, self.sources.get(Side.CANDIDATE, ""), purpose)))

    def assemble(self, sides: Mapping[Side, Evidence], /) -> Outcome[Self]:
        """Pairs candidate and reference evidence, adds detail crops, and constructs randomized trials."""
        whole, pictured = Evidence.merge(tuple(sides.values())), self.medium not in {Medium.FILM, Medium.INTERFACE}
        frames = tuple(
            copy.replace(frame, side=side, content=frame.content or frame.source, specimen=frame.specimen or own.identity, gray=frame.gray if pictured else None)
            for side, own in sides.items()
            for frame, _ in own.frames
        )
        doubled = len(frames) - len({frame.file for frame in frames})
        if doubled:
            return Error(Fault.of(Reason.INVALID, self.subject, f"{doubled} pictures share the view, light, place, setting and moment of another"))
        beside = Matching.of(frames, copy.replace(self, rasters=whole.rasters).file_stems)
        singles = () if Side.REFERENCE in sides else tuple((frame,) for track in group_tracks(frames) for frame in sample_clip_frames(track))
        held = copy.replace(
            self,
            matching=copy.replace(beside, pairs=_add_detail_crops(beside.pairs, self.seed)),
            singles=tuple(frame for (frame,) in _add_detail_crops(singles, self.seed)),
            origins={side: evidence.provenance for side, evidence in sides.items()},
            sources={side: evidence.identity for side, evidence in sides.items()},
            faults=whole.faults,
            motion=whole.motion,
            omitted=whole.omitted,
            rasters=whole.rasters,
        )
        return Ok(_build_trials(held, tuple(pair for pair in beside.pairs if pair[0].crop)))

    def match_exposure(self) -> Outcome[Self]:
        """Matches mean linear luminance of candidate tracks to the reference whenever exposure is uncalibrated."""
        unlit = tuple(
            pair for pair in self.matching.pairs if self.medium.uses_controlled_lighting and not pair[0].crop and pair[0].channel is None and Factor.EXPOSURE in pair[0].unknown | pair[1].unknown
        )
        linear = srgb_eotf(numpy.arange(256) / 255.0)

        def apply_gains(levels: tuple[float, ...], /) -> Self:
            tracks = grouped((own.source_key, light) for (own, _), light in zip(unlit, batched(levels, 2, strict=True), strict=True))
            gains = {track: sum(real for _, real in held) / max(sum(made for made, _ in held), 1e-6) for track, held in tracks.items()}
            pairs = tuple((copy.replace(own, gain=gains.get(own.source_key, 1.0)), other) for own, other in self.matching.pairs)
            return copy.replace(self, matching=copy.replace(self.matching, pairs=pairs))

        frames = ((frame, self.source_path(frame)) for pair in unlit for frame in pair)
        return visit_frames(frames, lambda _, codes: Ok(float(linear[codes].mean((0, 1)) @ BT709_RGB_TO_XYZ[1]))).map(apply_gains)

    def measure_textures(self) -> Self:
        """Computes relative texture metrics over shared flat material crops, recording failures in `omitted`."""
        flat = tuple(pair for pair in self.matching.pairs if pair[0].channel is None and pair[0].pitch is not None and pair[0].light in {"", Light.OVERCAST, Light.SUN})
        squares = (crop_view_alike(pair, self.seed, (4, CROP_SIZE)) for pair in _uncropped(flat))
        pairs = tuple(cut for cut in chain((pair for pair in flat if pair[0].crop), *squares) if min(frame.resolution for frame in cut) >= 64)

        def load_texture(frame: Frame, /) -> Outcome[Texture]:
            source = self.source_path(frame)
            files = {channel: source.with_name(f"{channel}.npy") for channel in Channel}
            if frame.bounds is not None or not files[Channel.COLOR].is_file():
                return read_frame(frame, source).map(lambda codes: Texture.of(srgb_eotf(codes / 255.0)))
            planes = keyed((channel, read_with(partial(numpy.load, mmap_mode="r"), file)) for channel, file in files.items() if file.is_file())
            return planes.map(lambda held: Texture.of(held[Channel.COLOR], roughness=held.get(Channel.ROUGHNESS), height=held.get(Channel.HEIGHT)))

        def summarize(textures: tuple[Texture, ...], /) -> Self:
            made, unseen = textures[::2], {Measure.PALETTE for own, _ in pairs if own.gray}
            apart = {measure: value for measure, value in relative_differences(made, textures[1::2]).items() if measure not in unseen}
            summary_measures = ("fine detail", Measure.EDGES), ("tone range", Measure.TONE_RANGE), ("hue spread", Measure.PALETTE)
            kept = {name: float(numpy.median([patch.value(measure) for patch in made])) for name, measure in summary_measures if measure not in unseen}
            return copy.replace(
                self,
                measures={str(measure): abs(value) for measure, value in apart.items()},
                readings={str(measure): _MEASURE_LABELS[measure][value < 0.0] for measure, value in apart.items()},
                statistics={name: value for name, value in kept.items() if math.isfinite(value)},
            )

        found = completed(load_texture(frame) for pair in pairs for frame in pair).map(summarize) if pairs and self.medium is Medium.MATERIAL and not self.faults else Ok(self)
        return found.default_with(lambda faults: copy.replace(self, omitted=(*self.omitted, *(f"measures: {fault.message}" for fault in faults))))

    @classmethod
    def account(cls, folder: Path, /) -> RecordFile[Self]:
        """Record file storing `comparison.json` under `folder` without persisting `home`."""
        return RecordFile(path=folder / "comparison.json", decoder=msgspec.json.Decoder(cls), encoder=lambda held: msgspec.json.encode(copy.replace(held, home="")))

    def save(self) -> Outcome[Self]:
        """Persists `comparison.json` and returns the round-tripped record with `home` restored."""
        held = self.account(self.folder)
        return held.write(self).bind(lambda _: held.read()).map(lambda own: copy.replace(own, home=self.home))


class PreparedComparison(msgspec.Struct, frozen=True, kw_only=True):
    """Comparison plan pairing already captured evidence with pending drawings per `(side, variant)`."""

    comparison: Comparison
    captured: Mapping[Side, Evidence]
    drawings: Mapping[tuple[Side, str], tuple[Drawing, tuple[SurfaceRegion, ...]]]
    described: Mapping[Side, str]

    async def render(self, open_renderer: Callable[[], Awaitable[Outcome[Renderer]]], /) -> Outcome[Comparison]:
        """Renders pending regions, assembles both sides, matches exposure, measures textures, and saves."""

        async def render_drawing(drawing: Drawing, regions: tuple[SurfaceRegion, ...], /) -> Outcome[Evidence]:
            return await (await open_renderer()).abind(lambda renderer: renderer.render(drawing, regions))

        def finalize(rendered: tuple[Evidence, ...], /) -> Outcome[Comparison]:
            made = zip((side for side, _ in self.drawings), rendered, strict=True)
            return self.comparison.assemble(_merge_sides(self.captured, made)).bind(Comparison.match_exposure).map(Comparison.measure_textures).bind(Comparison.save)

        evidence = completed(await gathered(*starmap(render_drawing, self.drawings.values())))
        return await to_thread.run_sync(evidence.bind, finalize)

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


def shuffled[T](rng: numpy.random.Generator, rows: tuple[T, ...], /) -> tuple[T, ...]:
    """Returns `rows` in a random permutation drawn from `rng`."""
    return tuple(rows[at] for at in rng.permutation(len(rows)))


def _build_trials(comparison: Comparison, squares: tuple[tuple[Frame, Frame], ...], /) -> Comparison:
    draw, real, alone = comparison.rng("trials"), comparison.reference_provenance.route.recorded, comparison.anchor is None
    visible = tuple(pair for pair in squares or comparison.matching.pairs if pair[0].channel is None and pair[0].content != pair[1].content)
    distinct = tuple({pair[0].identity: pair for pair in {pair[1].identity: pair for pair in visible}.values()}.values())
    ordered_pairs = sorted(shuffled(draw, distinct), key=lambda pair: not pair[0].crop or min(frame.resolution for frame in pair) < CROP_SIZE)
    samples = tuple(tuple(frame.specimen for frame in side) for side in zip(*ordered_pairs, strict=True))
    ranked = sorted((max(side[:at].count(side[at]) for side in samples), at) for at in range(len(ordered_pairs)))
    chosen = tuple(ordered_pairs[at] for rank, at in ranked if alone or not rank)[: comparison.sample_limits[1]]
    tests = tuple(pair_orders if draw.integers(2) else pair_orders[::-1] for pair_orders in starmap(partial(Pair.both_orders, Role.TEST), chosen))

    photographs = tuple((view[-1],) for view in comparison.views if real and alone and view[-1].channel is None)
    small = islice((view for view in _uncropped(photographs) if view[0].is_whole_still), 2)
    halves = tuple(part for view in small for part in crop_view_alike(view, comparison.seed, (3, CROP_SIZE)))
    real_ones = combinations((frame for (frame,) in shuffled(draw, (*photographs, *halves))), 2)
    alike = (pair for pair in real_ones if (pair[0].names, bool(pair[0].gray)) == (pair[1].names, bool(pair[1].gray)) and not pair[0].differences(pair[1]) and align_frame_pair(*pair) == pair)
    controls = (Pair(role=Role.REFERENCE, left=left.file, right=right.file) for left, right in islice(alike, 2))
    spoiled = chain.from_iterable(Pair.both_orders(Role.DEGRADED, other, other) for _, other in chosen[:1] if alone)

    rows = (*(test for test, _ in tests), *(copy.replace(swap, role=Role.SWAPPED) for _, swap in tests), *controls, *spoiled)
    ordered = tuple(copy.replace(pair, file=f"pair-{nth:02}.png") for nth, pair in enumerate(shuffled(draw, rows), 1))
    names = {(pair.right, pair.left): pair.file for pair in ordered if pair.role is Role.TEST}
    return copy.replace(comparison, controls=tuple(part for (part,) in halves), pairs=tuple(copy.replace(pair, twin=names.get((pair.left, pair.right), "")) for pair in ordered))


def _uncropped[P: tuple[Frame, ...]](views: Iterable[P], /) -> Iterator[P]:
    held = tuple(views)
    cropped = {view[0].source_key for view in held if view[0].crop}
    return (view for view in held if not view[0].crop and view[0].source_key not in cropped)


def _add_detail_crops[P: tuple[Frame, ...]](views: tuple[P, ...], seed: int, /) -> tuple[P, ...]:
    def cuts(view: P, /) -> Iterator[P]:
        columns, rows = view[0].size
        halfway = ((2, math.isqrt(min(columns, rows) * CROP_SIZE)),) if min(columns, rows) > 10 * CROP_SIZE else ()
        return crop_view_alike(view, seed, *halfway, (min(MAX_TRIALS, columns // CROP_SIZE * (rows // CROP_SIZE)), CROP_SIZE))

    reduced = (view for view in _uncropped(views) if view[0].is_whole_still and max(view[0].size) > WHOLE_SIZE and min(view[0].size) >= CROP_SIZE)
    return (*views, *chain.from_iterable(map(cuts, reduced)))


# --- [PREPARATION]


def _merge_sides(captured: Mapping[Side, Evidence], made: Iterable[tuple[Side, Evidence]], /) -> Mapping[Side, Evidence]:
    sides = {**captured, **{side: Evidence.merge(pieces) for side, pieces in grouped(made).items()}}
    return {side: sides[side] for side in Side if side in sides}


def _align_film_sides(comparison: Comparison, recorded: Mapping[Side, Evidence], /) -> Outcome[Mapping[Side, Evidence]]:
    tracks = grouped(((own.source_key, other.source_key), (own, other)) for own, other in comparison.matching.pairs if not own.crop)
    chosen = tuple(pair for held in tracks.values() for pair in held[:: len(held) // 5 + 1])
    whole = {(side, frame.source_key): frame.size for side, evidence in recorded.items() for frame, _ in evidence.frames}

    def overlap_crops(pairs: tuple[tuple[Frame, Frame], ...], found: Registration, /) -> Iterator[tuple[tuple[Side, tuple[object, ...]], tuple[int, int, int, int]]]:
        left, top, width, height = numpy.array([frame.source_bounds for frame in pairs[0]]).T
        middles = numpy.stack((left + width / 2.0, top + height / 2.0), 1)
        ends = (numpy.array(((0.0, 0.0), whole[frame.side, frame.source_key])) for frame in pairs[0])
        spans = found.overlap(*((corners - middle) / across for corners, middle, across in zip(ends, middles, width, strict=True)))
        for frame, span, middle, across in zip(pairs[0], spans, middles, width, strict=True):
            x, y, right, down = map(int, numpy.rint(span * across + middle).flat)
            yield (frame.side, frame.source_key), (x, y, right - x, down - y)

    def apply_alignment(planes: tuple[NDArray[numpy.float64], ...], /) -> Mapping[Side, Evidence]:
        laid = grouped(((own.source_key, other.source_key), Registration.of(*pair)) for (own, other), pair in zip(chosen, batched(planes, 2, strict=True), strict=True))
        middle = {track: numpy.median([(held.scale, *held.shift, held.agreement) for held in found], 0).tolist() for track, found in laid.items()}
        found = {track: Registration(scale=scale, shift=(right, down), agreement=agreement) for track, (scale, right, down, agreement) in middle.items()}
        framed = {track: held for track, held in found.items() if held.agreement >= 0.6 and max(abs(held.scale - 1.0), *map(abs, held.shift)) > 0.005}
        kept = dict(chain.from_iterable(overlap_crops(tracks[track], held) for track, held in framed.items()))

        def crop_frame(side: Side, frame: Frame, /) -> Frame:
            x, y, across, down = kept.get((side, frame.source_key), (0, 0, *frame.size))
            return frame if (across, down) == frame.size else frame.cropped((x, y, across, down), (across, down))

        return {side: copy.replace(own, frames=tuple((crop_frame(side, frame), path) for frame, path in own.frames)) for side, own in recorded.items()}

    return visit_frames(((frame.reduced(512.0 / min(frame.size)), comparison.source_path(frame)) for pair in chosen for frame in pair), lambda _, codes: Ok(codes.mean(-1))).map(apply_alignment)


def prepare_comparison(catalog: Catalog, subject: Subject, selection: Selection, /, *, study: str, home: Path, reference: str | None = None) -> Outcome[PreparedComparison]:
    """Loads candidate and reference sources and plans any rendering regions needed to compare them.

    Returns:
        A `PreparedComparison` keyed by a content digest stable across file paths and Mahak code revisions.
    """

    def build_plan(medium: Medium, subjects: Mapping[Side, Subject], lights: tuple[Conditions, ...], sources: tuple[Evidence | Mapping[str, Drawing], ...], /) -> Outcome[PreparedComparison]:
        crossed = next((own for own in (selection.thickness, *(item.thickness for item in subjects.values())) if own is not None), None)

        def fill_thickness(frame: Frame, /) -> Frame:
            lacks = crossed is not None and frame.light == Light.TRANSMITTED and Factor.THICKNESS in frame.unknown
            return copy.replace(frame, thickness=crossed, unknown=frame.unknown - {Factor.THICKNESS}) if lacks else frame

        captured = {
            side: copy.replace(own, frames=tuple((fill_thickness(frame), path) for frame, path in own.frames)) for side, own in zip(subjects, sources, strict=True) if isinstance(own, Evidence)
        }
        surfaces = {side: own for side, own in zip(subjects, sources, strict=True) if not isinstance(own, Evidence)}
        absent = frozenset(channel for held in surfaces.values() for drawing in held.values() if isinstance(drawing, MapSetDrawing) for channel in drawing.missing_channels)
        views, opposite = tuple(view for view in medium.views if view in (selection.view or View)), tuple(frame for evidence in captured.values() for frame, _ in evidence.frames)

        def plan_drawing_regions(side: Side, name: str, drawing: Drawing, piece: tuple[int, int], /) -> Iterator[SurfaceRegion]:
            shown = (drawing, *(other for own, held in surfaces.items() if own is not side for other in held.values()))
            spans = tuple(zip(*(own.bounds for own in shown if own.bounds is not None), strict=True))
            bounds, texel = (min(spans[0]), min(spans[1])) if spans else None, max(own.texel for own in shown) if len(shown) > 1 else 0.0
            asked = plan_regions(side, views, selection.seed, lights=lights, bounds=bounds, texel=texel, thickness=crossed, pixels=selection.pixels, opposite=opposite, piece=piece)
            for region in asked:
                follows = content_digest(drawing.name, render_code_digest(), region)
                frames = tuple(
                    copy.replace(frame, source=f"{follows}-{frame.match_label}", specimen=frame.specimen if frame.crop else name or frame.specimen, estimated=drawing.estimated)
                    for frame in region.frames
                    if frame.channel not in absent
                )
                if frames:
                    yield copy.replace(region, frames=frames)

        drawings = {(side, name): (own, tuple(plan_drawing_regions(side, name, own, (at, len(held))))) for side, held in surfaces.items() for at, (name, own) in enumerate(held.items())}
        foreseen = tuple(
            (side, Evidence(frames=tuple((frame, Path()) for region in shown for frame in region.frames), identity=own.name, provenance=own.provenance)) for (side, _), (own, shown) in drawings.items()
        )
        synonyms = (name for item in subjects.values() if isinstance(item.source, MaterialDesign) for name in item.source.synonyms)
        own, described = subjects[Side.CANDIDATE], {side: item.source.describe(medium) for side, item in subjects.items()}

        def stamp_digest(recorded: Mapping[Side, Evidence], held: Comparison, /) -> PreparedComparison:
            said = tuple((side, source, stated, (specimen, held.file_stems.get(source, ""))) for side, evidence in recorded.items() for source, specimen, stated in evidence.said)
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
            digest = content_digest(medium, selection.seed, crossed, own.anchor, held.reference_provenance.route.recorded, taken, made)
            return PreparedComparison(comparison=copy.replace(held, digest=digest), captured=recorded, drawings=drawings, described=described)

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
        seen = comparison.assemble(_merge_sides(captured, foreseen)).bind(lambda held: _align_film_sides(held, captured)) if medium is Medium.FILM and len(captured) == len(Side) else Ok(captured)
        return seen.bind(lambda recorded: comparison.assemble(_merge_sides(recorded, foreseen)).map(partial(stamp_digest, recorded)))

    def resolve_both(beside: Mapping[Side, Subject], /) -> Outcome[PreparedComparison]:
        match tuple(dict.fromkeys(item.medium for item in (subject, *beside.values()) if item.medium is not None)):
            case (medium,):
                own = Ok(subject) if subject.medium is medium else copy.replace(catalog, medium=medium).resolve(subject.word)
                sides = own.map(lambda held: {Side.CANDIDATE: held, **beside})
                return sides.bind(
                    lambda held: combined(selection.resolve_lights(catalog.cache), completed(item.source.load(item.name) for item in held.values())).bind(partial(build_plan, medium, held))
                )
            case ():
                asked = "; ".join(f"`{medium}` for {medium.lead.removeprefix('Judge ').partition(',')[0].rstrip('.')}" for medium in Medium)
                return Error(Fault.of(Reason.UNMET, subject.name, f"Name what both are graded as: {asked}", member="--medium"))
            case mediums:
                return Error(Fault.of(Reason.INVALID, subject.name, f"It is a {mediums[0]} and its reference a {mediums[1]}"))

    near = copy.replace(catalog, medium=subject.medium, width=subject.width or catalog.width)
    match reference, subject.reference:
        case str(word), _:
            return near.resolve(word).bind(lambda held: resolve_both({Side.REFERENCE: held}))
        case _, "":
            return resolve_both({})
        case _, own:
            return copy.replace(near, folder=subject.folder).resolve(own).map_error(partial(scope_faults, subject.name)).bind(lambda held: resolve_both({Side.REFERENCE: held}))
