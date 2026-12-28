"""A comparison: the pictures of both sides beside each other at one scale, crop and exposure, and the trials made of them."""

from collections.abc import Iterable, Iterator, Mapping
import copy
from enum import auto, StrEnum
from functools import cached_property, reduce
from itertools import chain, combinations, islice
import math
from pathlib import Path

from expression import Error, Ok
import msgspec
import numpy

from rasm.mahak.rubric.attributes import CONTESTS, FEWEST, TRIALS
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import Codes, visited
from rasm.mahak.subjects.sources import Anchor, Evidence, Provenance
from rasm.mahak.views.frames import differences, Frame, Side
from rasm.mahak.views.lights import Light
from rasm.mahak.views.matching import Coverage, crops, cut_alike, matched, Matching, shared, tracks, watched
from rasm.mahak.views.shots import CROP, View, WHOLE
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, srgb_eotf
from rasm.records.faults import completed, Fault, Outcome, Reason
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

    file: str
    role: Role
    left: str
    right: str
    made: Position | None
    twin: str = ""


# --- [COMPARISONS]


class Comparison(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """What a study shows a judge, with the source of each picture.

    `digest` names it by all it was planned from, the same on every machine: its pictures, what is stated of them and
    its settings. `subject`, `word`, `study`, the folder of that study as `home` and the file of each source in
    `rasters` stay out of it. `families` are the names that count as recognizing either side and `thickness` the meters
    light from behind crosses in both. `matching` holds what stands together with crops of it, `singles` the pictures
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
        first = next((pair for pair in stills if pair[0].view in {None, View.ARM} and pair[0].light in {None, Light.OVERCAST}), next(iter(stills), ()))
        return tuple(first[at] for at in self.draw("recognition").permutation(len(first)))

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

        It opens no picture, so planned frames are assembled as drawn ones are. The first assembly gives the comparison
        its digest, which it keeps when its planned pictures are replaced by drawn ones.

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
            matching=copy.replace(beside, pairs=tuple(_detailed(beside.pairs, self.seed))),
            singles=tuple(frame for (frame,) in _detailed(singles, self.seed)),
            origins={side: evidence.provenance for side, evidence in sides.items()},
            sources={side: evidence.identity for side, evidence in sides.items()},
            faults=whole.faults,
            motion=whole.motion,
            omitted=whole.omitted,
            rasters=whole.rasters,
        )
        stated = copy.replace(held, subject="", word="", study="", home="", digest="", rasters={})
        return Ok(copy.replace(held, digest=self.digest or named(stated)).tried())

    def tried(self) -> "Comparison":
        """Shuffles its trials: as many as a claim takes beside the real thing or a made one, and for an anchor one for each sample."""
        real, alone = self.real_reference, self.anchor is None
        controls = tuple(_halves(self)) if real and alone else ()
        opposite = tuple(other for _, other in self.matching.pairs) if real and alone else ()
        pairs = trials(self.matching.pairs, (*opposite, *controls), self.draw("trials"), most=TRIALS if real else CONTESTS, repeats=alone)
        return copy.replace(self, controls=controls, pairs=pairs)

    def exposed(self) -> "Outcome[Comparison]":
        """Shows each made picture as bright as the photograph beside it where neither side settles the exposure of both, as a camera would have, and a clip as bright as all of its pictures together.

        How bright the thing itself is stays open then. Media that bring a light of their own keep it.

        Returns:
            Comparison with the light each picture is shown with, or the fault of a picture that cannot be read.
        """
        unlit = tuple(pair for pair in self.matching.pairs if self.medium.lit and not pair[0].crop and pair[0].channel is None and None in {pair[0].white, pair[1].white})

        linear = srgb_eotf(numpy.arange(256) / 255.0)

        def shown(levels: tuple[tuple[float, ...], ...], /) -> "Comparison":
            tracks = grouped((own.uncut, light) for (own, _), light in zip(unlit, zip(*levels, strict=True), strict=True))
            gains = {track: sum(real for _, real in held) / max(sum(made for made, _ in held), 1e-6) for track, held in tracks.items()}
            pairs = tuple((copy.replace(own, gain=gains.get(own.uncut, 1.0)), other) for own, other in self.matching.pairs)
            return copy.replace(self, matching=copy.replace(self.matching, pairs=pairs))

        sides = (((frame, self.source(frame)) for frame in side) for side in zip(*unlit, strict=True))
        return completed(visited(side, lambda _, codes: Ok(float(linear[codes].mean((0, 1)) @ BT709_RGB_TO_XYZ[1]))) for side in sides).map(shown) if unlit else Ok(self)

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

# --- [TRIALS]


def trials(matched: Iterable[tuple[Frame, Frame]], real: Iterable[Frame], draw: numpy.random.Generator, /, *, most: int, repeats: bool = True) -> tuple[Pair, ...]:
    """Mixes test pairs, their swaps and controls, without exposing their roles.

    The controls are pairs of `real` pictures that show the same meters at the same size in one view and light, and one reference picture beside its own spoiled copy, on either side
    in turn, so a judge that answers by the side is sure to miss one of them.

    Args:
        matched: Pictures of both sides beside each other, and crops of them.
        real: Pictures of a real reference to show beside each other, none beside a made one.
        draw: Random stream of the study.
        most: Test pairs to show at most.
        repeats: Whether a sample is shown again once every other one was, and controls beside them. An anchor takes neither.

    Returns:
        Pairs in the order a judge sees them. Test pairs show as many different samples as both sides hold before one comes back, each first in a crop at native size where it has one.
    """
    visible = tuple(pair for pair in matched if pair[0].channel is None and pair[0].content != pair[1].content)
    distinct = tuple({pair[0].identity: pair for pair in {pair[1].identity: pair for pair in visible}.values()}.values())
    shuffled = sorted((distinct[at] for at in draw.permutation(len(distinct))), key=lambda pair: not pair[0].crop or min(frame.resolution for frame in pair) < CROP)
    samples = tuple(tuple(frame.specimen for frame in side) for side in zip(*shuffled, strict=True))
    ranks = tuple(max(side[:at].count(side[at]) for side in samples) for at in range(len(shuffled)))
    chosen = tuple(pair for rank, pair in sorted(zip(ranks, shuffled, strict=True), key=lambda row: row[0]) if repeats or not rank)[:most]

    tests = tuple((Role.TEST, own.file, other.file, bool(draw.integers(2)), at) for at, (own, other) in enumerate(chosen))
    swaps = tuple((Role.SWAPPED, own, other, not turned, at) for _, own, other, turned, at in tests)
    originals = tuple(frame for frame in real if frame.channel is None)
    mixed = combinations([originals[at] for at in draw.permutation(len(originals))], 2)
    alike = ((first, second) for first, second in mixed if first.names == second.names and not differences(first, second) and shared(first, second) == (first, second))
    controls = (
        *((Role.REFERENCE, first.file, second.file, bool(draw.integers(2)), -1) for first, second in islice(alike, 2)),
        *((Role.DEGRADED, other.file, other.file, turned, -1) for _, other in chosen[:1] if repeats for turned in (False, True)),
    )
    rows = (*tests, *swaps, *controls)
    order = tuple(rows[at] for at in draw.permutation(len(rows)))
    names = {at: f"pair-{nth:02}.png" for nth, (role, _, _, _, at) in enumerate(order, 1) if role is Role.TEST}
    return tuple(
        Pair(
            file=f"pair-{nth:02}.png",
            role=role,
            left=other if turned else own,
            right=own if turned else other,
            made=None if role is Role.REFERENCE else Position.RIGHT if turned else Position.LEFT,
            twin=names[at] if role is Role.SWAPPED else "",
        )
        for nth, (role, own, other, turned, at) in enumerate(order, 1)
    )


def degraded(codes: Codes, /) -> Codes:
    """Quantizes coarsely and samples every sixth pixel, a loss any judge who looks can see."""
    block = codes[::6, ::6] // 32 * 32 + 16
    return numpy.asarray(numpy.repeat(numpy.repeat(block, 6, 0), 6, 1)[: codes.shape[0], : codes.shape[1]], dtype=numpy.uint8)


# --- [ASSEMBLY]


def named(*values: object) -> str:
    """Names values by their content, numbers to nine digits, as the last ones differ between the math libraries of two systems."""
    plain = msgspec.json.Decoder(float_hook=lambda text: f"{float(text):.9g}").decode(msgspec.json.encode(values, order="deterministic"))
    return content_hash(Comparison, plain).hex()


def _detailed[P: tuple[Frame, ...]](views: tuple[P, ...], seed: int, /) -> Iterator[P]:
    """Yields each view with the crops a judge needs of a still it sees reduced, unless they were drawn beside it: some at its own pixels, and in one more than ten times as wide two halfway between them and the whole."""
    drawn = {view[0].uncut for view in views if view[0].crop}
    for view in views:
        yield view
        columns, rows = view[0].columns, view[0].rows
        least = min(columns, rows)
        if view[0].plain and view[0].uncut not in drawn and max(columns, rows) > WHOLE and least >= CROP:
            halfway = crops(columns, rows, 2, seed, size=math.isqrt(least * CROP)) if least > 10 * CROP else ()
            yield from cut_alike(view, chain(halfway, crops(columns, rows, min(TRIALS, columns // CROP * (rows // CROP)), seed)))


def _halves(comparison: Comparison, /) -> Iterator[Frame]:
    """Cuts parts of a photograph too small for crops, as a judge is also shown two real pictures of one scale."""
    cropped = {other.uncut for _, other in comparison.matching.pairs if other.crop}
    small = tuple(other for _, other in comparison.matching.pairs if other.plain and other.uncut not in cropped)
    return (part for frame in small[:2] for (part,) in cut_alike((frame,), crops(frame.columns, frame.rows, 3, comparison.seed)))
