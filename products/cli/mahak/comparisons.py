"""Matched evidence, blind trials and measurements for a single comparison."""

from collections.abc import Callable, Iterable, Iterator, Mapping
import copy
from enum import auto, StrEnum
from functools import cached_property, partial, reduce
from itertools import batched, chain, combinations, islice, starmap
import math
from pathlib import Path
from typing import Final, Self

from expression import Error, Ok
import msgspec
import numpy

from rasm.mahak.rubric.attributes import CONTEST_PAIRS, MAX_TRIALS
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import ImageCodes, read_clip
from rasm.mahak.subjects.sources import Anchor, Evidence, Provenance
from rasm.mahak.views.frames import Factor, Frame, Side
from rasm.mahak.views.lights import Light
from rasm.mahak.views.matching import align_frame_pair, Coverage, crop_view_alike, group_tracks, Matching, sample_clip_frames
from rasm.mahak.views.shots import Channel, CROP_SIZE, WHOLE_SIZE
from rasm.rasters.analysis.texture import Measure, relative_differences, Texture
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, srgb_eotf
from rasm.rasters.files.clips import Crop, read_crops
from rasm.records.faults import completed, Fault, keyed, Outcome, Reason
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
    """Left and right conceal the candidate until the reveal."""

    LEFT = auto()
    RIGHT = auto()


class Role(StrEnum):
    """Only tests and their reversals count toward preference."""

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
        """Candidate on the left first, then on the right."""
        return cls(role=role, left=candidate.file, right=other.file, made=Position.LEFT), cls(role=role, left=other.file, right=candidate.file, made=Position.RIGHT)


class Compared(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """Fields shared by a comparison and every grade recorded for it."""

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

    @property
    def reference_provenance(self) -> Provenance:
        """Provenance of the reference side, or an empty provenance when absent."""
        return self.origins.get(Side.REFERENCE, Provenance())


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
        """One label per captured track, in presentation order."""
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
        """Includes the extra reference crops used as controls."""
        return {frame.file: frame for frame in self.frames}

    @cached_property
    def references(self) -> Mapping[str, tuple[Frame, ...]]:
        """Reference views paired with each candidate picture, in presentation order."""
        return grouped((own.file, other) for own, other in self.matching.pairs)

    @cached_property
    def independent_samples(self) -> int:
        """Count of test pairs introducing disjoint specimens on both sides."""
        tests = (frozenset((self.pictures[file].side, self.pictures[file].specimen) for file in (pair.left, pair.right)) for pair in self.pairs if pair.role is Role.TEST)
        fresh = reduce(lambda held, shown: held if held & shown else held | shown, tests, frozenset[tuple[Side, str]]())
        return len(fresh) // len(Side)

    def visit_frames[T](self, frames: Iterable[Frame], use: Callable[[int, ImageCodes], Outcome[T]], /) -> Outcome[tuple[T, ...]]:
        """Stream display-coded crops in source groups and return results in the requested order."""
        parts = (Crop(path=Path(self.rasters[frame.source]), picture=frame.index, region=frame.source_bounds, size=frame.size, gain=frame.gain, gray=frame.gray) for frame in frames)
        return read_crops(parts, use, clip=read_clip)

    def rng(self, purpose: str, /) -> numpy.random.Generator:
        """Deterministic random stream keyed by study, seed, candidate identity, and `purpose`."""
        return numpy.random.default_rng(int.from_bytes(content_hash(Comparison, self.study, self.seed, self.sources.get(Side.CANDIDATE, ""), purpose)))

    def assemble(self, captured: Mapping[Side, Evidence], drawn: Iterable[tuple[Side, Evidence]] = (), /) -> "Outcome[Comparison]":
        """Pairs candidate and reference evidence, adds detail crops, and constructs randomized trials."""
        evidence = {**captured, **{side: Evidence.merge(pieces) for side, pieces in grouped(drawn).items()}}
        sides = {side: evidence[side] for side in Side if side in evidence}
        whole, pictured = Evidence.merge(tuple(sides.values())), self.medium not in {Medium.FILM, Medium.INTERFACE}
        frames = tuple(
            copy.replace(frame, side=side, content=frame.content or frame.source, specimen=frame.specimen or own.identity, gray=frame.gray if pictured else None)
            for side, own in sides.items()
            for frame, _ in own.frames
        )
        if doubled := len(frames) - len({frame.file for frame in frames}):
            return Error(Fault.of(Reason.INVALID, self.subject, f"{doubled} pictures share the view, light, place, setting and moment of another"))
        indexed = copy.replace(self, rasters=whole.rasters)
        beside = Matching.of(frames, indexed.file_stems)
        singles = () if Side.REFERENCE in sides else tuple((frame,) for track in group_tracks(frames) for frame in sample_clip_frames(track))
        held = copy.replace(
            indexed,
            matching=copy.replace(beside, pairs=_detail_crops(beside.pairs, self.seed)),
            singles=tuple(frame for (frame,) in _detail_crops(singles, self.seed)),
            origins={side: piece.provenance for side, piece in sides.items()},
            sources={side: piece.identity for side, piece in sides.items()},
            faults=whole.faults,
            motion=whole.motion,
            omitted=whole.omitted,
        )
        return Ok(_trials(held, tuple(pair for pair in beside.pairs if pair[0].crop)))

    def match_exposure(self) -> "Outcome[Comparison]":
        """Matches mean linear luminance of candidate tracks to the reference whenever exposure is uncalibrated."""
        unlit = tuple(
            pair for pair in self.matching.pairs if self.medium.uses_controlled_lighting and not pair[0].crop and pair[0].channel is None and Factor.EXPOSURE in pair[0].unknown | pair[1].unknown
        )
        linear = srgb_eotf(numpy.arange(256) / 255.0)

        def apply_gains(levels: tuple[float, ...], /) -> "Comparison":
            tracks = grouped((own.source_key, light) for (own, _), light in zip(unlit, batched(levels, 2, strict=True), strict=True))
            gains = {track: sum(real for _, real in held) / max(sum(made for made, _ in held), 1e-6) for track, held in tracks.items()}
            pairs = tuple((copy.replace(own, gain=gains.get(own.source_key, 1.0)), other) for own, other in self.matching.pairs)
            return copy.replace(self, matching=copy.replace(self.matching, pairs=pairs))

        return self.visit_frames(chain.from_iterable(unlit), lambda _, codes: Ok(float(linear[codes].mean((0, 1)) @ BT709_RGB_TO_XYZ[1]))).map(apply_gains)

    def measure_textures(self) -> "Comparison":
        """Computes relative texture metrics over shared flat material crops, recording failures in `omitted`."""
        if self.medium is not Medium.MATERIAL or self.faults:
            return self
        flat = tuple(pair for pair in self.matching.pairs if pair[0].channel is None and pair[0].pitch is not None and pair[0].light in {"", Light.OVERCAST, Light.SUN})
        squares = (crop_view_alike(pair, self.seed, (4, CROP_SIZE)) for pair in _uncropped(flat))
        pairs = tuple(cut for cut in chain((pair for pair in flat if pair[0].crop), *squares) if min(frame.resolution for frame in cut) >= 64)

        def load_texture(frame: Frame, /) -> Outcome[Texture]:
            source = Path(self.rasters[frame.source])
            files = {channel: source.with_name(f"{channel}.npy") for channel in Channel}
            if frame.bounds is not None or not files[Channel.COLOR].is_file():
                return self.visit_frames((frame,), lambda _, codes: Ok(Texture.of(srgb_eotf(codes / 255.0)))).map(lambda held: held[0])
            planes = keyed((channel, read_with(partial(numpy.load, mmap_mode="r"), file)) for channel, file in files.items() if file.is_file())
            return planes.map(lambda held: Texture.of(held[Channel.COLOR], roughness=held.get(Channel.ROUGHNESS), height=held.get(Channel.HEIGHT)))

        def summarize(textures: tuple[Texture, ...], /) -> "Comparison":
            made, unseen = textures[::2], {Measure.PALETTE for own, _ in pairs if own.gray}
            apart = {measure: value for measure, value in relative_differences(made, textures[1::2]).items() if measure not in unseen}
            summary_measures = ("fine detail", Measure.EDGES), ("tone range", Measure.TONE_RANGE), ("hue spread", Measure.PALETTE)
            kept = {name: float(numpy.median([measure.statistic(patch) for patch in made])) for name, measure in summary_measures if measure not in unseen}
            return copy.replace(
                self,
                measures={str(measure): abs(value) for measure, value in apart.items()},
                readings={str(measure): _MEASURE_LABELS[measure][value < 0.0] for measure, value in apart.items()},
                statistics={name: value for name, value in kept.items() if math.isfinite(value)},
            )

        found = completed(load_texture(frame) for pair in pairs for frame in pair).map(summarize) if pairs else Ok(self)
        return found.default_with(lambda faults: copy.replace(self, omitted=(*self.omitted, *(f"measures: {fault.message}" for fault in faults))))

    @staticmethod
    def account(folder: Path, /) -> "RecordFile[Comparison]":
        """Record file storing `comparison.json` under `folder` without persisting `home`."""
        return RecordFile(path=folder / "comparison.json", decoder=msgspec.json.Decoder(Comparison), encoder=lambda held: msgspec.json.encode(copy.replace(held, home="")))

    def save(self) -> "Outcome[Comparison]":
        """Persists `comparison.json` and returns the round-tripped record with `home` restored."""
        held = self.account(self.folder)
        return held.write(self).bind(lambda _: held.read()).map(lambda own: copy.replace(own, home=self.home))


# --- [OPERATIONS] -----------------------------------------------------------------------


def shuffled[T](rng: numpy.random.Generator, rows: tuple[T, ...], /) -> tuple[T, ...]:
    """Permutes indices so NumPy never coerces a frame or a pair into an array."""
    return tuple(rows[at] for at in rng.permutation(len(rows)))


def _trials(comparison: Comparison, squares: tuple[tuple[Frame, Frame], ...], /) -> Comparison:
    draw, real, testing = comparison.rng("trials"), comparison.reference_provenance.route.recorded, comparison.anchor is None
    visible = tuple(pair for pair in squares or comparison.matching.pairs if pair[0].channel is None and pair[0].content != pair[1].content)
    distinct = tuple({pair[0].identity: pair for pair in {pair[1].identity: pair for pair in visible}.values()}.values())
    ordered_pairs = sorted(shuffled(draw, distinct), key=lambda pair: not pair[0].crop or min(frame.resolution for frame in pair) < CROP_SIZE)
    occurrences = grouped(((side, frame.specimen), at) for at, pair in enumerate(ordered_pairs) for side, frame in enumerate(pair))
    ranks = {(side, at): rank for (side, _), positions in occurrences.items() for rank, at in enumerate(positions)}
    ranked = sorted((max(ranks[0, at], ranks[1, at]), at) for at in range(len(ordered_pairs)))
    chosen = tuple(ordered_pairs[at] for rank, at in ranked if testing or not rank)[: comparison.sample_limits[1]]
    tests = tuple(pair_orders if draw.integers(2) else pair_orders[::-1] for pair_orders in starmap(partial(Pair.both_orders, Role.TEST), chosen))

    photographs = tuple((view[-1],) for view in comparison.views if real and testing and view[-1].channel is None)
    small = islice((view for view in _uncropped(photographs) if view[0].is_whole_still), 2)
    halves = tuple(part for view in small for part in crop_view_alike(view, comparison.seed, (3, CROP_SIZE)))
    real_ones = combinations((frame for (frame,) in shuffled(draw, (*photographs, *halves))), 2)
    alike = (pair for pair in real_ones if (pair[0].names, bool(pair[0].gray)) == (pair[1].names, bool(pair[1].gray)) and not pair[0].differences(pair[1]) and align_frame_pair(*pair) == pair)
    controls = (Pair(role=Role.REFERENCE, left=left.file, right=right.file) for left, right in islice(alike, 2))
    spoiled = chain.from_iterable(Pair.both_orders(Role.DEGRADED, other, other) for _, other in chosen[:1] if testing)

    rows = (*(test for test, _ in tests), *(copy.replace(swap, role=Role.SWAPPED) for _, swap in tests), *controls, *spoiled)
    ordered = tuple(copy.replace(pair, file=f"pair-{nth:02}.png") for nth, pair in enumerate(shuffled(draw, rows), 1))
    names = {(pair.right, pair.left): pair.file for pair in ordered if pair.role is Role.TEST}
    return copy.replace(comparison, controls=tuple(part for (part,) in halves), pairs=tuple(copy.replace(pair, twin=names.get((pair.left, pair.right), "")) for pair in ordered))


def _uncropped[P: tuple[Frame, ...]](views: Iterable[P], /) -> Iterator[P]:
    held = tuple(views)
    cropped = {view[0].source_key for view in held if view[0].crop}
    return (view for view in held if not view[0].crop and view[0].source_key not in cropped)


def _detail_crops[P: tuple[Frame, ...]](views: tuple[P, ...], seed: int, /) -> tuple[P, ...]:
    def cuts(view: P, /) -> Iterator[P]:
        columns, rows = view[0].size
        halfway = ((2, math.isqrt(min(columns, rows) * CROP_SIZE)),) if min(columns, rows) > 10 * CROP_SIZE else ()
        return crop_view_alike(view, seed, *halfway, (min(MAX_TRIALS, columns // CROP_SIZE * (rows // CROP_SIZE)), CROP_SIZE))

    reduced = (view for view in _uncropped(views) if view[0].is_whole_still and max(view[0].size) > WHOLE_SIZE and min(view[0].size) >= CROP_SIZE)
    return (*views, *chain.from_iterable(map(cuts, reduced)))
