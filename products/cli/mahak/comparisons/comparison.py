"""A comparison: the pictures of both sides beside each other at one scale, crop and exposure, and the trials made of them."""

from collections.abc import Iterable, Iterator, Mapping
import copy
from enum import auto, StrEnum
from functools import cached_property, partial, reduce
from itertools import batched, chain, combinations, islice, starmap
import math
from pathlib import Path
from typing import Self

from expression import Error, Ok
import msgspec
import numpy

from rasm.mahak.rubric.attributes import CONTESTS, FEWEST, TRIALS
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import Codes, visited
from rasm.mahak.subjects.sources import Anchor, Evidence, Provenance
from rasm.mahak.views.frames import differences, Factor, Frame, Side
from rasm.mahak.views.lights import Light
from rasm.mahak.views.matching import Coverage, crops, cut_alike, matched, Matching, shared, tracks, watched
from rasm.mahak.views.shots import CROP, View, WHOLE
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, srgb_eotf
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.files import RecordFile
from rasm.records.hashes import content_hash
from rasm.records.iterables import grouped

# --- [TYPES] ----------------------------------------------------------------------------

# --- [TRIALS]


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
    """The private attribution of an anonymous trial, `file` the name a judge knows it by: the pictures at both positions, the position of the made one and the trial it swaps."""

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


# --- [COMPARISONS]


class Comparison(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """What a study shows a judge, with the source of each picture.

    `digest` names it by what both sides are and by its settings, the same on every machine wherever the folder of its
    study, `home`, and the file of each source, in `rasters`, lie. `families` are the names that count as recognizing
    either side and `thickness` the meters light from behind crosses in both. `matching` holds what stands together with crops of it, `singles` the pictures
    of a candidate without a reference and `controls` parts of a real one shown beside each other. `measures` say how
    far the textures of both sides stand apart, `readings` which way, and `statistics` what those of the candidate hold.
    """

    subject: str
    word: str = ""
    medium: Medium
    study: str
    home: str = ""
    digest: str = ""
    seed: int = 0
    families: frozenset[str] = frozenset()
    thickness: float | None = None
    matching: Matching = Matching()
    singles: tuple[Frame, ...] = ()
    controls: tuple[Frame, ...] = ()
    origins: Mapping[Side, Provenance] = {}
    sources: Mapping[Side, str] = {}
    anchor: Anchor | None = None
    pairs: tuple[Pair, ...] = ()
    faults: tuple[str, ...] = ()
    motion: Mapping[str, float] = {}
    measures: Mapping[str, float] = {}
    readings: Mapping[str, str] = {}
    statistics: Mapping[str, float] = {}
    missing: str = ""
    omitted: tuple[str, ...] = ()
    rasters: Mapping[str, str] = {}

    # --- [IDENTITY]

    @property
    def route(self) -> str:
        """Production route of each source recorded in the comparison."""
        return " / ".join(f"{side} {origin.route}" for side, origin in self.origins.items())

    @property
    def folder(self) -> Path:
        """Where its study keeps the account of it and what a grade cites."""
        return Path(self.home) / "comparisons" / self.digest[:8]

    @cached_property
    def coverage(self) -> Coverage:
        """What its matched pictures settle and lack."""
        return Coverage.of(self.medium, self.matching, self.called, thickness=self.thickness)

    @cached_property
    def called(self) -> Mapping[str, str]:
        """What the file of each source is called, nothing for one still to be drawn."""
        return {source: name for source, file in self.rasters.items() if (name := Path(file).name.partition(".")[0])}

    @property
    def beside(self) -> tuple[str, ...]:
        """Which file stands beside which, or beside a drawing of its own."""
        whole = {own.uncut: (own, other) for own, other in reversed(self.matching.pairs) if not own.crop}
        return tuple(" beside ".join(self.called.get(frame.source, "a drawing") for frame in pair) for pair in reversed(whole.values()))

    @property
    def unsaid(self) -> tuple[str, ...]:
        """What the origins of both sides leave out."""
        return tuple(f"{side} states no {', '.join(origin.lacking)}" for side, origin in self.origins.items() if origin.lacking)

    @property
    def lacking(self) -> tuple[str, ...]:
        """What it needs before a judge can complete a grade of it: what no picture settles, the samples a claim takes and the pictures it had to leave out."""
        least, apart = FEWEST if self.real_reference else CONTESTS, ", unless each shows a piece of its own, as `#pieces` behind a folder says" if len(self.beside) > self.independent else ""
        few = (f"{self.independent} of the {least} independent samples a claim takes{apart}",) if self.pairs and self.anchor is None and self.independent < least else ()
        shown = self.coverage.lacking if Side.REFERENCE in self.origins else ("something real or made to stand beside, as `--reference` names it",)
        return (*shown, *few, *filter(None, (self.missing,)), *self.omitted)

    @property
    def real_reference(self) -> bool:
        """Whether the opposite side is the real thing, straight off an instrument. A map set is a made one, whatever recorded it."""
        reference = self.origins.get(Side.REFERENCE)
        return reference is not None and reference.route.recorded

    # --- [FRAMES]

    @cached_property
    def views(self) -> tuple[tuple[Frame, ...], ...]:
        """The matched sides of each view, or a single side for a subject without a reference."""
        return self.matching.pairs or tuple((frame,) for frame in self.singles)

    @cached_property
    def frames(self) -> tuple[Frame, ...]:
        """Every picture a judge can be shown."""
        return tuple(chain(chain.from_iterable(self.views), self.controls))

    @cached_property
    def pictures(self) -> Mapping[str, Frame]:
        """The frame behind each picture name."""
        return {frame.file: frame for frame in self.frames}

    @cached_property
    def neutral(self) -> tuple[Frame, ...]:
        """Both sides of one plain still in random order, by which a stranger names the substance."""
        stills = tuple(pair for pair in self.views if self.medium is Medium.MATERIAL and pair[0].plain)
        first = next((pair for pair in stills if pair[0].view in {None, View.ARM} and pair[0].light in {"", Light.OVERCAST}), next(iter(stills), ()))
        return mixed(self.draw("recognition"), first)

    @cached_property
    def independent(self) -> int:
        """Test pairs whose samples no earlier one has shown, which is what their count proves. A sample is one piece of a real thing, however many pictures show it, or one place of a made one."""

        def joined(held: frozenset[tuple[Side, str]], shown: frozenset[tuple[Side, str]], /) -> frozenset[tuple[Side, str]]:
            return held if held & shown else held | shown

        tests = (frozenset((self.pictures[file].side, self.pictures[file].specimen) for file in (pair.left, pair.right)) for pair in self.pairs if pair.role is Role.TEST)
        return len(reduce(joined, tests, frozenset[tuple[Side, str]]())) // len(Side)

    def source(self, frame: Frame, /) -> Path:
        """The file behind a frame or any cut of it."""
        return Path(self.rasters[frame.source])

    def draw(self, purpose: str, /) -> numpy.random.Generator:
        """A random stream of its own for one purpose of this study, whatever is added to the reference or stated later."""
        return numpy.random.default_rng(int.from_bytes(content_hash(Comparison, self.study, self.seed, self.sources.get(Side.CANDIDATE, ""), purpose)))

    # --- [ASSEMBLY]

    def assembled(self, sides: Mapping[Side, Evidence], /) -> "Outcome[Comparison]":
        """Stands the pictures of both sides beside each other at the scale and crop they share, cuts both at the same places and shuffles the trials.

        It opens no picture, so planned frames are assembled as drawn ones are.

        Returns:
            Comparison, or `INVALID` where two pictures of one side answer to one name.
        """
        whole = Evidence.joined(tuple(sides.values()))
        frames = tuple(copy.replace(frame, side=side, content=frame.content or frame.source, specimen=frame.specimen or own.identity) for side, own in sides.items() for frame, _ in own.frames)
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
        """Shuffles test pairs, their swaps and controls, without exposing their roles.

        Test pairs are as many as a claim takes beside the real thing or a made one. They show as many different samples
        as both sides hold before one comes back, each first in a crop at native size where it has one. Beside a real
        reference stand pairs of two real pictures that show the same meters at the same size in one view and light.
        One reference picture stands beside its own spoiled copy, on either side in turn, so a judge that answers by
        the side is sure to miss one of them. An anchor shows each sample once and takes no controls.

        Returns:
            Comparison with its pairs in the order a judge sees them.
        """
        draw, real, alone = self.draw("trials"), self.real_reference, self.anchor is None
        visible = tuple(pair for pair in self.matching.pairs if pair[0].channel is None and pair[0].content != pair[1].content)
        distinct = tuple({pair[0].identity: pair for pair in {pair[1].identity: pair for pair in visible}.values()}.values())
        shuffled = sorted(mixed(draw, distinct), key=lambda pair: not pair[0].crop or min(frame.resolution for frame in pair) < CROP)
        samples = tuple(tuple(frame.specimen for frame in side) for side in zip(*shuffled, strict=True))
        ranked = sorted((max(side[:at].count(side[at]) for side in samples), at) for at in range(len(shuffled)))
        chosen = tuple(shuffled[at] for rank, at in ranked if alone or not rank)[: TRIALS if real else CONTESTS]
        tests = tuple(both if draw.integers(2) else both[::-1] for both in starmap(partial(Pair.both, Role.TEST), chosen))

        photographs = tuple((other,) for _, other in self.matching.pairs if real and alone and other.channel is None)
        small = islice((view for view in uncropped(photographs) if view[0].plain), 2)
        halves = tuple(part for view in small for part in cut_alike(view, crops(view[0].columns, view[0].rows, 3, self.seed)))
        real_ones = combinations((frame for (frame,) in mixed(draw, (*photographs, *halves))), 2)
        alike = (pair for pair in real_ones if pair[0].names == pair[1].names and not differences(*pair) and shared(*pair) == pair)
        controls = (Pair(role=Role.REFERENCE, left=left.file, right=right.file) for left, right in islice(alike, 2))
        spoiled = chain.from_iterable(Pair.both(Role.DEGRADED, other, other) for _, other in chosen[:1] if alone)

        rows = (*(test for test, _ in tests), *(copy.replace(swap, role=Role.SWAPPED) for _, swap in tests), *controls, *spoiled)
        ordered = tuple(copy.replace(pair, file=f"pair-{nth:02}.png") for nth, pair in enumerate(mixed(draw, rows), 1))
        names = {(pair.right, pair.left): pair.file for pair in ordered if pair.role is Role.TEST}
        return copy.replace(self, controls=tuple(part for (part,) in halves), pairs=tuple(copy.replace(pair, twin=names.get((pair.left, pair.right), "")) for pair in ordered))

    def exposed(self) -> "Outcome[Comparison]":
        """Shows each made picture as bright as the photograph beside it where neither side settles the exposure of both, as a camera would have, and a clip as bright as all of its pictures together.

        How bright the thing itself is stays open then. Media that bring a light of their own keep it.

        Returns:
            Comparison with the light each picture is shown with, or the fault of a picture that cannot be read.
        """
        unlit = tuple(pair for pair in self.matching.pairs if self.medium.lit and not pair[0].crop and pair[0].channel is None and Factor.EXPOSURE in pair[0].unknown | pair[1].unknown)
        linear = srgb_eotf(numpy.arange(256) / 255.0)

        def shown(levels: tuple[float, ...], /) -> "Comparison":
            tracks = grouped((own.uncut, light) for (own, _), light in zip(unlit, batched(levels, 2, strict=True), strict=True))
            gains = {track: sum(real for _, real in held) / max(sum(made for made, _ in held), 1e-6) for track, held in tracks.items()}
            pairs = tuple((copy.replace(own, gain=gains.get(own.uncut, 1.0)), other) for own, other in self.matching.pairs)
            return copy.replace(self, matching=copy.replace(self.matching, pairs=pairs))

        frames = ((frame, self.source(frame)) for pair in unlit for frame in pair)
        return visited(frames, lambda _, codes: Ok(float(linear[codes].mean((0, 1)) @ BT709_RGB_TO_XYZ[1]))).map(shown)

    # --- [ACCOUNT]

    @staticmethod
    def account(folder: Path, /) -> "RecordFile[Comparison]":
        """The file a study keeps a comparison in, which names no folder of its machine but those of the sources."""
        return RecordFile(path=folder / "comparison.json", decoder=msgspec.json.Decoder(Comparison), encoder=lambda held: msgspec.json.encode(copy.replace(held, home="")))

    def written(self) -> "Outcome[Comparison]":
        """Keeps its account, and answers with it as every later run reads it."""
        held = self.account(self.folder)
        return held.write(self).bind(lambda _: held.read()).map(lambda own: copy.replace(own, home=self.home))


# --- [OPERATIONS] -----------------------------------------------------------------------


def degraded(codes: Codes, /) -> Codes:
    """Quantizes coarsely and samples every sixth pixel, a loss any judge who looks can see."""
    block = codes[::6, ::6] // 32 * 32 + 16
    return numpy.asarray(numpy.repeat(numpy.repeat(block, 6, 0), 6, 1)[: codes.shape[0], : codes.shape[1]], dtype=numpy.uint8)


def named(*values: object) -> str:
    """Names values by their content, numbers to nine digits, as the last ones differ between the math libraries of two systems."""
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
    """Adds the crops a judge needs of each still it sees reduced, unless they were drawn beside it: some at its own pixels, and in one more than ten times as wide two halfway between them and the whole."""

    def cuts(view: P, /) -> Iterator[P]:
        columns, rows = view[0].columns, view[0].rows
        least = min(columns, rows)
        halfway = crops(columns, rows, 2, seed, size=math.isqrt(least * CROP)) if least > 10 * CROP else ()
        return cut_alike(view, chain(halfway, crops(columns, rows, min(TRIALS, columns // CROP * (rows // CROP)), seed)))

    reduced = (view for view in uncropped(views) if view[0].plain and max(view[0].columns, view[0].rows) > WHOLE and min(view[0].columns, view[0].rows) >= CROP)
    return (*views, *chain.from_iterable(map(cuts, reduced)))
