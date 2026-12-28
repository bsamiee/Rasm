"""A comparison: the pictures of both sides at one scale, crop and exposure, and the trials made of them."""

from collections.abc import Iterable, Iterator, Mapping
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

from rasm.mahak.rubric.attributes import CONTESTS, FEWEST, TRIALS
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import displayed, visited
from rasm.mahak.subjects.sources import Anchor, Evidence, Provenance
from rasm.mahak.views.frames import differences, Factor, Frame, Side
from rasm.mahak.views.lights import Light
from rasm.mahak.views.matching import Coverage, crops, cut_alike, matched, Matching, shared, tracks, watched, worded
from rasm.mahak.views.shots import Channel, CROP, WHOLE
from rasm.rasters.analysis.texture import Measure, relative_differences, Texture
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, srgb_eotf
from rasm.records.faults import completed, Fault, keyed, Outcome, Reason
from rasm.records.files import read_with, RecordFile
from rasm.records.hashes import content_hash
from rasm.records.iterables import grouped

# --- [VALUES] ---------------------------------------------------------------------------

READINGS: Final[Mapping[Measure, tuple[str, str]]] = {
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
    """An anonymous side of a pair."""

    LEFT = auto()
    RIGHT = auto()


class Role(StrEnum):
    """The purpose a pair is shown for."""

    TEST = auto()
    SWAPPED = auto()
    REFERENCE = auto()
    DEGRADED = auto()


class Pair(msgspec.Struct, frozen=True, kw_only=True):
    """An anonymous trial by the `file` a judge knows: the pictures at both positions, where the made one stands and the trial it swaps."""

    file: str = ""
    role: Role
    left: str
    right: str
    made: Position | None = None
    twin: str = ""

    @classmethod
    def both(cls, role: Role, made: Frame, other: Frame, /) -> tuple[Self, Self]:
        """Stands a made picture on the left of another and on its right."""
        return cls(role=role, left=made.file, right=other.file, made=Position.LEFT), cls(role=role, left=other.file, right=made.file, made=Position.RIGHT)


class Compared(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """What a grade repeats of its comparison. `digest` names it by what both sides are and by its settings, `measures` say how far the textures stand apart and `readings` which way."""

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
    """What a study shows a judge.

    `families` are names that count as recognizing either side, `thickness` the meters light crosses in both, `singles`
    the pictures of a candidate without a reference, `controls` parts of a real one shown beside each other, `statistics`
    what the textures of the candidate hold and `rasters` the file of each source on this machine.
    """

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
        """Where its study keeps it."""
        return Path(self.home) / "comparisons" / self.digest[:8]

    @cached_property
    def coverage(self) -> Coverage:
        """What its matched pictures settle and lack, a thing somebody made settling as little of the real one as its route says."""
        shown, route = Coverage.of(self.medium, self.matching, self.called, thickness=self.thickness), self.opposite.route
        made = shown.settled.difference(route.settles)
        real = (f"something real to stand beside for {worded(made)}, as the route of its reference is `{route}`",) if made else ()
        return copy.replace(shown, settled=shown.settled - made, lacking=(*shown.lacking, *real))

    @cached_property
    def called(self) -> Mapping[str, str]:
        """The name of the file of each source, none for one still to be drawn."""
        return {source: name for source, file in self.rasters.items() if (name := Path(file).name.partition(".")[0])}

    @property
    def beside(self) -> tuple[str, ...]:
        """Which file stands beside which."""
        whole = {own.uncut: (own, other) for own, other in reversed(self.matching.pairs) if not own.crop}
        return tuple(" beside ".join(self.called.get(frame.source, "a drawing") for frame in pair) for pair in reversed(whole.values()))

    @property
    def unsaid(self) -> tuple[str, ...]:
        """What the origins of both sides leave out."""
        return tuple(f"{side} states no {origin.lacking}" for side, origin in self.origins.items() if origin.lacking)

    @property
    def lacking(self) -> tuple[str, ...]:
        """What it needs before a judge can complete a grade of it."""
        (least, _), apart = self.claim, ", unless each shows a piece of its own, as `#pieces` behind a folder says" if len(self.beside) > self.independent else ""
        few = (f"{self.independent} of the {least} independent samples a claim takes{apart}",) if self.pairs and self.anchor is None and self.independent < least else ()
        shown = self.coverage.lacking if Side.REFERENCE in self.origins else ("something real or made to stand beside, as `--reference` names it",)
        return (*shown, *few, *filter(None, (self.missing,)), *self.omitted)

    @property
    def opposite(self) -> Provenance:
        """The origin of the reference, unstated where there is none."""
        return self.origins.get(Side.REFERENCE, Provenance())

    @property
    def real_reference(self) -> bool:
        """Whether the reference is the real thing, straight off an instrument."""
        return self.opposite.route.recorded

    @property
    def claim(self) -> tuple[int, int]:
        """The fewest independent samples a claim takes, and the most test pairs that are shown for it."""
        return (FEWEST, TRIALS) if self.real_reference else (CONTESTS, CONTESTS)

    @cached_property
    def views(self) -> tuple[tuple[Frame, ...], ...]:
        """Both sides of each view, each saying no more than is known of both, or one without a reference."""
        return tuple((own.beside(other), other.beside(own)) for own, other in self.matching.pairs) or tuple((frame,) for frame in self.singles)

    @cached_property
    def frames(self) -> tuple[Frame, ...]:
        """Every picture a judge can be shown."""
        return tuple(chain(chain.from_iterable(self.views), self.controls))

    @cached_property
    def pictures(self) -> Mapping[str, Frame]:
        """The frame behind each picture name."""
        return {frame.file: frame for frame in self.frames}

    @cached_property
    def independent(self) -> int:
        """Test pairs whose samples no earlier one has shown: one piece of a real thing in however many pictures, or one place of a made one."""
        tests = (frozenset((self.pictures[file].side, self.pictures[file].specimen) for file in (pair.left, pair.right)) for pair in self.pairs if pair.role is Role.TEST)
        fresh = reduce(lambda held, shown: held if held & shown else held | shown, tests, frozenset[tuple[Side, str]]())
        return len(fresh) // len(Side)

    def source(self, frame: Frame, /) -> Path:
        """The file behind a frame or any cut of it."""
        return Path(self.rasters[frame.source])

    def draw(self, purpose: str, /) -> numpy.random.Generator:
        """A random stream for one purpose, the same whatever is added to the reference."""
        return numpy.random.default_rng(int.from_bytes(content_hash(Comparison, self.study, self.seed, self.sources.get(Side.CANDIDATE, ""), purpose)))

    def assembled(self, sides: Mapping[Side, Evidence], /) -> "Outcome[Comparison]":
        """Stands the pictures of both sides, planned or drawn, beside each other, cuts both at the same places and shuffles the trials. A frame of a film or a screen is the thing itself, so one without color stays as it is."""
        whole, pictured = Evidence.joined(tuple(sides.values())), self.medium not in {Medium.FILM, Medium.INTERFACE}
        frames = tuple(
            copy.replace(frame, side=side, content=frame.content or frame.source, specimen=frame.specimen or own.identity, gray=frame.gray if pictured else None)
            for side, own in sides.items()
            for frame, _ in own.frames
        )
        doubled = len(frames) - len({frame.file for frame in frames})
        if doubled:
            return Error(Fault.of(Reason.INVALID, self.subject, f"{doubled} pictures share the view, light, place, setting and moment of another"))
        beside = matched(frames, copy.replace(self, rasters=whole.rasters).called)
        singles = () if Side.REFERENCE in sides else tuple((frame,) for track in tracks(frames) for frame in watched(track))
        held = copy.replace(
            self,
            matching=copy.replace(beside, pairs=_detailed(beside.pairs, self.seed)),
            singles=tuple(frame for (frame,) in _detailed(singles, self.seed)),
            origins={side: evidence.provenance for side, evidence in sides.items()},
            sources={side: evidence.identity for side, evidence in sides.items()},
            faults=whole.faults,
            motion=whole.motion,
            omitted=whole.omitted,
            rasters=whole.rasters,
        )
        return Ok(held.tried())

    def tried(self) -> "Comparison":
        """Shuffles test pairs, their swaps and controls. Tests show each sample before one comes back, in a crop at native size where there is one, and an anchor each once without controls."""
        draw, real, alone = self.draw("trials"), self.real_reference, self.anchor is None
        visible = tuple(pair for pair in self.matching.pairs if pair[0].channel is None and pair[0].content != pair[1].content)
        distinct = tuple({pair[0].identity: pair for pair in {pair[1].identity: pair for pair in visible}.values()}.values())
        shuffled = sorted(mixed(draw, distinct), key=lambda pair: not pair[0].crop or min(frame.resolution for frame in pair) < CROP)
        samples = tuple(tuple(frame.specimen for frame in side) for side in zip(*shuffled, strict=True))
        ranked = sorted((max(side[:at].count(side[at]) for side in samples), at) for at in range(len(shuffled)))
        chosen = tuple(shuffled[at] for rank, at in ranked if alone or not rank)[: self.claim[1]]
        tests = tuple(both if draw.integers(2) else both[::-1] for both in starmap(partial(Pair.both, Role.TEST), chosen))

        photographs = tuple((view[-1],) for view in self.views if real and alone and view[-1].channel is None)
        small = islice((view for view in uncropped(photographs) if view[0].plain), 2)
        halves = tuple(part for view in small for part in cut_alike(view, crops(view[0].columns, view[0].rows, 3, self.seed)))
        real_ones = combinations((frame for (frame,) in mixed(draw, (*photographs, *halves))), 2)
        alike = (pair for pair in real_ones if (pair[0].names, bool(pair[0].gray)) == (pair[1].names, bool(pair[1].gray)) and not differences(*pair) and shared(*pair) == pair)
        controls = (Pair(role=Role.REFERENCE, left=left.file, right=right.file) for left, right in islice(alike, 2))
        spoiled = chain.from_iterable(Pair.both(Role.DEGRADED, other, other) for _, other in chosen[:1] if alone)

        rows = (*(test for test, _ in tests), *(copy.replace(swap, role=Role.SWAPPED) for _, swap in tests), *controls, *spoiled)
        ordered = tuple(copy.replace(pair, file=f"pair-{nth:02}.png") for nth, pair in enumerate(mixed(draw, rows), 1))
        names = {(pair.right, pair.left): pair.file for pair in ordered if pair.role is Role.TEST}
        return copy.replace(self, controls=tuple(part for (part,) in halves), pairs=tuple(copy.replace(pair, twin=names.get((pair.left, pair.right), "")) for pair in ordered))

    def exposed(self) -> "Outcome[Comparison]":
        """Shows each made picture as bright as the photograph beside it where a side leaves its exposure open, as a camera would have, and a clip as bright as all of its pictures together."""
        unlit = tuple(pair for pair in self.matching.pairs if self.medium.lit and not pair[0].crop and pair[0].channel is None and Factor.EXPOSURE in pair[0].unknown | pair[1].unknown)
        linear = srgb_eotf(numpy.arange(256) / 255.0)

        def shown(levels: tuple[float, ...], /) -> "Comparison":
            tracks = grouped((own.uncut, light) for (own, _), light in zip(unlit, batched(levels, 2, strict=True), strict=True))
            gains = {track: sum(real for _, real in held) / max(sum(made for made, _ in held), 1e-6) for track, held in tracks.items()}
            pairs = tuple((copy.replace(own, gain=gains.get(own.uncut, 1.0)), other) for own, other in self.matching.pairs)
            return copy.replace(self, matching=copy.replace(self.matching, pairs=pairs))

        frames = ((frame, self.source(frame)) for pair in unlit for frame in pair)
        return visited(frames, lambda _, codes: Ok(float(linear[codes].mean((0, 1)) @ BT709_RGB_TO_XYZ[1]))).map(shown)

    def measured(self) -> "Comparison":
        """Measures the textures of both sides over the flat crops they share, and over squares of pictures too small for crops. Black and white says nothing of a palette. What cannot be measured keeps nobody from judging, and is named among what is left out."""
        flat = tuple(pair for pair in self.matching.pairs if pair[0].channel is None and pair[0].pitch is not None and pair[0].light in {"", Light.OVERCAST, Light.SUN})
        squares = (cut_alike(pair, crops(pair[0].columns, pair[0].rows, 4, self.seed)) for pair in uncropped(flat))
        pairs = tuple(cut for cut in chain((pair for pair in flat if pair[0].crop), *squares) if min(frame.resolution for frame in cut) >= 64)

        def held(frame: Frame, /) -> Outcome[Texture]:
            source = self.source(frame)
            files = {channel: source.with_name(f"{channel}.npy") for channel in Channel}
            if frame.bounds is not None or not files[Channel.COLOR].is_file():
                return displayed(frame, source).map(lambda codes: Texture.of(srgb_eotf(codes / 255.0)))
            planes = keyed((channel, read_with(partial(numpy.load, mmap_mode="r"), file)) for channel, file in files.items() if file.is_file())
            return planes.map(lambda held: Texture.of(held[Channel.COLOR], roughness=held.get(Channel.ROUGHNESS), height=held.get(Channel.HEIGHT)))

        def compared(textures: tuple[Texture, ...], /) -> "Comparison":
            made, unseen = textures[::2], {Measure.PALETTE for own, _ in pairs if own.gray}
            apart = {measure: value for measure, value in relative_differences(made, textures[1::2]).items() if measure not in unseen}
            told = ("fine detail", Measure.EDGES), ("tone range", Measure.TONE_RANGE), ("hue spread", Measure.PALETTE)
            kept = {name: float(numpy.median([patch.value(measure) for patch in made])) for name, measure in told if measure not in unseen}
            return copy.replace(
                self,
                measures={str(measure): abs(value) for measure, value in apart.items()},
                readings={str(measure): READINGS[measure][value < 0.0] for measure, value in apart.items()},
                statistics={name: value for name, value in kept.items() if math.isfinite(value)},
            )

        found = completed(held(frame) for pair in pairs for frame in pair).map(compared) if pairs and self.medium is Medium.MATERIAL and not self.faults else Ok(self)
        return found.default_with(lambda faults: copy.replace(self, omitted=(*self.omitted, *(f"measures: {fault.message}" for fault in faults))))

    @staticmethod
    def account(folder: Path, /) -> "RecordFile[Comparison]":
        """The file a study keeps a comparison in, whose own folder stays out of it."""
        return RecordFile(path=folder / "comparison.json", decoder=msgspec.json.Decoder(Comparison), encoder=lambda held: msgspec.json.encode(copy.replace(held, home="")))

    def written(self) -> "Outcome[Comparison]":
        """Keeps it, and answers with it as every later run reads it."""
        held = self.account(self.folder)
        return held.write(self).bind(lambda _: held.read()).map(lambda own: copy.replace(own, home=self.home))


# --- [OPERATIONS] -----------------------------------------------------------------------


def named(*values: object) -> str:
    """Names values by their content, numbers to nine digits, as math libraries differ in the last ones."""
    plain = msgspec.json.Decoder(float_hook=lambda text: f"{float(text):.9g}").decode(msgspec.json.encode(values, order="deterministic"))
    return content_hash(Comparison, plain).hex()


def mixed[T](draw: numpy.random.Generator, rows: tuple[T, ...], /) -> tuple[T, ...]:
    """Puts some rows in a random order."""
    return tuple(rows[at] for at in draw.permutation(len(rows)))


def uncropped[P: tuple[Frame, ...]](views: Iterable[P], /) -> Iterator[P]:
    """Keeps the views no crop among them was cut from."""
    held = tuple(views)
    cropped = {view[0].uncut for view in held if view[0].crop}
    return (view for view in held if not view[0].crop and view[0].uncut not in cropped)


def _detailed[P: tuple[Frame, ...]](views: tuple[P, ...], seed: int, /) -> tuple[P, ...]:
    """Adds crops of each still a judge sees reduced: some at its own pixels, and of one over ten times as wide two halfway to the whole."""

    def cuts(view: P, /) -> Iterator[P]:
        columns, rows = view[0].columns, view[0].rows
        least = min(columns, rows)
        halfway = crops(columns, rows, 2, seed, size=math.isqrt(least * CROP)) if least > 10 * CROP else ()
        return cut_alike(view, chain(halfway, crops(columns, rows, min(TRIALS, columns // CROP * (rows // CROP)), seed)))

    reduced = (view for view in uncropped(views) if view[0].plain and max(view[0].columns, view[0].rows) > WHOLE and min(view[0].columns, view[0].rows) >= CROP)
    return (*views, *chain.from_iterable(map(cuts, reduced)))
