"""A comparison: the pictures of both sides beside each other at one scale, crop and exposure, and the trials made of them."""

from collections.abc import Iterator, Mapping
from functools import cached_property, partial
from itertools import chain
from pathlib import Path
from typing import Self

from expression import Error, Ok
import msgspec
import numpy

from rasm.mahak.comparisons.pairs import independent, Pair, Role, trials
from rasm.mahak.comparisons.pictures import Codes, displayed, luminance
from rasm.mahak.rubric.attributes import CONTESTS, TRIALS
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import Anchor, Evidence, Provenance
from rasm.mahak.views.coverage import Coverage
from rasm.mahak.views.frames import Frame, Side
from rasm.mahak.views.lights import Light
from rasm.mahak.views.matching import crops, details, matched, Matching, tracks, watched
from rasm.mahak.views.shots import CROP, View, WHOLE
from rasm.rasters.files.images import write_codes
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.files import RecordFile
from rasm.records.hashes import content_hash
from rasm.records.iterables import grouped

# --- [TYPES] ----------------------------------------------------------------------------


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
    def commit(self) -> str:
        """Revision that made the candidate."""
        return self.origins[Side.CANDIDATE].revision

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
        return Coverage.of(self.medium, self.matching, thickness=self.thickness)

    @property
    def real_reference(self) -> bool:
        """Whether the opposite side is identified as the real thing, straight off an instrument. A map set is a made one, whatever recorded it."""
        reference = self.origins.get(Side.REFERENCE)
        return reference is not None and reference.identified and reference.route.recorded

    # --- [FRAMES]

    @property
    def matched(self) -> tuple[tuple[Frame, Frame], ...]:
        """Candidate and reference frames that stand beside each other at one scale, light, crop and exposure."""
        return self.matching.pairs

    @cached_property
    def views(self) -> tuple[tuple[Frame, ...], ...]:
        """The matched sides of each view, or a single side for a subject without a reference."""
        return self.matched or tuple((frame,) for frame in self.singles)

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
        stills = tuple(pair for pair in self.views if self.medium is Medium.MATERIAL and not pair[0].crop and not pair[0].moving and pair[0].channel is None)
        first = next((pair for pair in stills if pair[0].view in {None, View.ARM} and pair[0].light in {None, Light.OVERCAST}), next(iter(stills), ()))
        return tuple(first[at] for at in self.draw("recognition").permutation(len(first)))

    @cached_property
    def independent(self) -> int:
        """Test pairs in which neither side shows a sample an earlier one has shown, which is what their count proves."""
        tests = (pair for pair in self.pairs if pair.role is Role.TEST)
        return independent((own, other) for pair in tests for own, other in (sorted((self.pictures[pair.left], self.pictures[pair.right]), key=lambda frame: frame.side),))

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
        frames = tuple(
            msgspec.structs.replace(frame, side=side, content=frame.content or frame.source, specimen=frame.specimen or held.identity) for side, held in sides.items() for frame, _ in held.frames
        )
        doubled = len(frames) - len({frame.file for frame in frames})
        if doubled:
            return Error(Fault.of(Reason.INVALID, self.subject, f"{doubled} pictures share the view, light, place, setting and moment of another"))
        beside = matched(frames)
        singles = () if Side.REFERENCE in sides else tuple((frame,) for track in tracks(frames) for frame in watched(track))
        held = msgspec.structs.replace(
            self,
            matching=msgspec.structs.replace(beside, pairs=tuple(_detailed(beside.pairs, self.seed))),
            singles=tuple(frame for (frame,) in _detailed(singles, self.seed)),
            origins={side: evidence.provenance for side, evidence in sides.items()},
            sources={side: evidence.identity for side, evidence in sides.items()},
            faults=tuple(dict.fromkeys(fault for evidence in sides.values() for fault in evidence.faults)),
            motion={name: max(evidence.motion.get(name, 0.0) for evidence in sides.values()) for name in dict.fromkeys(name for evidence in sides.values() for name in evidence.motion)},
            omitted=tuple(item for evidence in sides.values() for item in evidence.omitted),
            rasters={frame.source: str(path) for evidence in sides.values() for frame, path in evidence.frames},
        )
        stated = msgspec.structs.replace(held, subject="", word="", study="", home="", digest="", rasters={})
        return Ok(msgspec.structs.replace(held, digest=self.digest or named(stated)).tried())

    def tried(self) -> Self:
        """Shuffles its trials: as many as a claim takes beside the real thing or a made one, and for an anchor one for each sample."""
        real, alone = self.real_reference, self.anchor is None
        controls = tuple(_halves(self)) if real and alone else ()
        opposite = tuple(other for _, other in self.matched) if real and alone else ()
        pairs = trials(self.matched, (*opposite, *controls), self.draw("trials"), most=TRIALS if real else CONTESTS, repeats=alone)
        return msgspec.structs.replace(self, controls=controls, pairs=pairs)

    def exposed(self) -> "Outcome[Comparison]":
        """Shows each made picture as bright as the photograph beside it where neither side settles the exposure of both, as a camera would have.

        How bright the thing itself is stays open then. Media that bring a light of their own keep it.

        Returns:
            Comparison with the light each picture is shown with, or the fault of a picture that cannot be read.
        """
        wholes = grouped((pair[0].track, pair) for pair in self.matched if not pair[0].crop and pair[0].channel is None and None in {pair[0].white, pair[1].white} and self.medium.lit)

        def gained(track: object, pair: tuple[Frame, Frame], /) -> Outcome[tuple[object, float]]:
            return completed(luminance(frame, self.source(frame)) for frame in pair).map(lambda levels: (track, levels[1] / max(levels[0], 1e-6)))

        def shown(gains: tuple[tuple[object, float], ...], /) -> "Comparison":
            held = dict(gains)
            pairs = tuple((msgspec.structs.replace(own, gain=held.get(msgspec.structs.replace(own, crop=0).track, 1.0)), other) for own, other in self.matched)
            return msgspec.structs.replace(self, matching=msgspec.structs.replace(self.matching, pairs=pairs))

        return completed(gained(track, pairs[0]) for track, pairs in wholes.items()).map(shown)

    # --- [ACCOUNT]

    @staticmethod
    def account(folder: Path, /) -> "RecordFile[Comparison]":
        """The file a study keeps a comparison in, which names no folder of its machine but those of the sources."""
        return RecordFile(path=folder / "comparison.json", decoder=msgspec.json.Decoder(Comparison), encoder=lambda held: msgspec.json.encode(msgspec.structs.replace(held, home="")))

    def written(self) -> "Outcome[Comparison]":
        """Keeps its account, and answers with it as every later run reads it."""
        held = self.account(self.folder)
        return held.write(self).bind(lambda _: held.read()).map(lambda own: msgspec.structs.replace(own, home=self.home))


# --- [OPERATIONS] -----------------------------------------------------------------------


def named(*values: object) -> str:
    """Names values by their content, numbers to nine digits, as the last ones differ between the math libraries of two systems."""
    plain = msgspec.json.Decoder(float_hook=lambda text: f"{float(text):.9g}").decode(msgspec.json.encode(values, order="deterministic"))
    return content_hash(Comparison, plain).hex()


def _detailed[P: tuple[Frame, ...]](views: tuple[P, ...], seed: int, /) -> Iterator[P]:
    """Yields each view with the crops a judge needs of it: none of a still shown whole at its own size, and none where they were drawn beside it."""
    drawn = {msgspec.structs.replace(view[0], crop=0).track for view in views if view[0].crop}
    for view in views:
        first = view[0]
        seen = first.crop or first.moving or first.channel is not None or first.track in drawn or max(first.columns, first.rows) <= WHOLE
        squares = () if seen else details(first.columns, first.rows, TRIALS, seed)
        yield view
        yield from (type(view)(frame.cut((x, y, size, size), (side, side), crop=nth) for frame in view) for nth, (x, y, size) in enumerate(squares, 1) for side in (min(size, CROP),))


def _halves(comparison: Comparison, /) -> Iterator[Frame]:
    """Cuts parts of a photograph too small for crops, as a judge is also shown two real pictures of one scale."""
    cropped = {msgspec.structs.replace(other, crop=0).track for _, other in comparison.matched if other.crop}
    small = tuple(other for _, other in comparison.matched if not other.crop and not other.moving and other.channel is None and other.track not in cropped)
    return (frame.cut((x, y, size, size), (size, size), crop=nth) for frame in small[:2] for nth, (x, y, size) in enumerate(crops(frame.columns, frame.rows, 3, comparison.seed), 1))


def marked(comparison: Comparison, frame: Frame, at: tuple[int, int], across: int, target: Path, /) -> Outcome[Path]:
    """Writes the neighborhood of a position in a displayed picture with a ring around what a judge located there."""
    (x, y), reach = at, max(across // 2 + 8, 16)
    left, top, size = frame.region(x, y, max(CROP // 2, 2 * (reach + 8)))

    def ringed(codes: Codes, /) -> Codes:
        rows, columns = numpy.ogrid[top : top + size, left : left + size]
        ring = numpy.abs(numpy.hypot(columns - x, rows - y) - reach) < 1.5
        return numpy.where(ring[..., None], numpy.array((255, 0, 255), numpy.uint8), codes)

    return displayed(frame.cut((left, top, size, size), (size, size)), comparison.source(frame)).map(ringed).bind(partial(write_codes, target))
