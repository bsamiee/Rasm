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
from rasm.mahak.subjects.captures import Anchor, Evidence, Provenance, Route
from rasm.mahak.views.frames import Frame, Side
from rasm.mahak.views.lights import Light
from rasm.mahak.views.matching import crops, details, matched, Matching, watched
from rasm.mahak.views.shots import CROP, View, WHOLE
from rasm.rasters.files.images import write_codes
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.files import atomic_write
from rasm.records.hashes import content_hash, file_hash
from rasm.records.mappings import grouped

# --- [TYPES] ----------------------------------------------------------------------------


class Comparison(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """What a study shows a judge, with the source of each picture.

    `matching` holds what stands together with crops of it, `singles` the pictures of a candidate without a reference
    and `controls` parts of a real one shown beside each other. `rasters` names the file of each source by its
    content, and `cache` the folder private evidence is written to. Neither is part of its identity.
    """

    subject: str
    medium: Medium
    study: str
    matching: Matching
    singles: tuple[Frame, ...] = ()
    controls: tuple[Frame, ...] = ()
    origins: Mapping[Side, Provenance]
    sources: Mapping[Side, str]
    anchor: Anchor | None = None
    pairs: tuple[Pair, ...] = ()
    faults: tuple[str, ...] = ()
    motion: Mapping[str, float] = {}
    missing: str = ""
    omitted: tuple[str, ...] = ()
    rasters: Mapping[str, str] = {}
    cache: str = ""

    # --- [IDENTITY]

    @property
    def commit(self) -> str:
        """Revision that made the candidate."""
        return self.origins[Side.CANDIDATE].revision

    @property
    def route(self) -> str:
        """Production route of each source recorded in the comparison."""
        return " / ".join(f"{side} {origin.route}" for side, origin in self.origins.items())

    @cached_property
    def digest(self) -> str:
        """Content identity of the evidence, shared by its studies."""
        return content_hash(Comparison, msgspec.structs.replace(self, study="", pairs=(), rasters={}, cache="")).hex()

    @property
    def folder(self) -> Path:
        """Private evidence of one study."""
        return Path(self.cache) / "comparisons" / self.digest / content_hash(Comparison, self.study).hex()

    @property
    def real_reference(self) -> bool:
        """Whether the opposite side is identified as the real thing, by a photograph or by what its medium accepts in place of one."""
        reference = self.origins.get(Side.REFERENCE)
        return reference is not None and reference.identified and (reference.route is Route.PHOTOGRAPH or (reference.route is Route.SCAN and self.medium.digitized))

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
        """A random stream of its own for one purpose of this study."""
        return numpy.random.default_rng(int.from_bytes(content_hash(Comparison, self.digest, self.study, purpose)))

    # --- [STUDIES]

    def tried(self) -> Self:
        """Shuffles its trials: as many as a claim takes beside the real thing or a made one, and for an anchor one for each sample."""
        real, alone = self.real_reference, self.anchor is None
        shown = tuple(other for _, other in self.matched) if real and alone else ()
        return msgspec.structs.replace(self, pairs=trials(self.matched, (*shown, *self.controls), self.draw("trials"), most=TRIALS if real else CONTESTS, repeats=alone))

    def exposed(self) -> "Outcome[Comparison]":
        """Shows each made picture as bright as the photograph beside it where neither side settles the exposure of both, as a camera would have, and shuffles its trials.

        How bright the thing itself is stays open then. A recording that is itself the real thing keeps its own light.

        Returns:
            Comparison with the light each picture is shown with, or the fault of a picture that cannot be read.
        """
        wholes = grouped((pair[0].track, pair) for pair in self.matched if not pair[0].crop and pair[0].channel is None and None in {pair[0].white, pair[1].white} and not self.medium.digitized)

        def gained(track: object, pair: tuple[Frame, Frame], /) -> Outcome[tuple[object, float]]:
            return completed(luminance(frame, self.source(frame)) for frame in pair).map(lambda levels: (track, levels[1] / max(levels[0], 1e-6)))

        def shown(gains: tuple[tuple[object, float], ...], /) -> "Comparison":
            held = dict(gains)
            pairs = tuple((msgspec.structs.replace(own, gain=held.get(msgspec.structs.replace(own, crop=0).track, 1.0)), other) for own, other in self.matched)
            return msgspec.structs.replace(self, matching=msgspec.structs.replace(self.matching, pairs=pairs)).tried()

        return completed(gained(track, pairs[0]) for track, pairs in wholes.items()).map(shown)

    def written(self) -> "Outcome[Comparison]":
        """Keeps its account in `comparison.json` of its folder."""
        return atomic_write(self.folder / "comparison.json", msgspec.json.encode(self)).map(lambda _: self)


# --- [OPERATIONS] -----------------------------------------------------------------------


def assembled(subject: str, medium: Medium, study: str, seed: int, sides: Mapping[Side, Evidence], /, *, cache: Path, anchor: Anchor | None = None, missing: str = "") -> Outcome[Comparison]:
    """Stands the pictures of both sides beside each other at the scale and crop they share, cuts both at the same places and shuffles the trials.

    It opens no picture, so planned frames that name a source are assembled as drawn ones are.

    Args:
        subject: Name of the candidate.
        medium: What it is graded as.
        study: Study the trials belong to.
        seed: Seed of the places crops are cut at.
        sides: What each side acquired.
        cache: Folder private evidence is written to.
        anchor: Loss a candidate made from a real original shows.
        missing: What the subject is known to lack.

    Returns:
        Comparison, or `INVALID` where two pictures of one side answer to one name.
    """

    def filled(side: Side, evidence: Evidence, frame: Frame, path: Path, /) -> Outcome[tuple[Frame, str]]:
        drawn = {} if frame.source else {"bounds": None}
        source = Ok(frame.source) if frame.source else file_hash(path).map(bytes.hex)
        return source.map(lambda held: (msgspec.structs.replace(frame, side=side, source=held, content=frame.content or held, specimen=frame.specimen or evidence.identity, **drawn), str(path)))

    def gathered(rows: tuple[tuple[Frame, str], ...], /) -> Outcome[Comparison]:
        frames = tuple(frame for frame, _ in rows)
        doubled = len(frames) - len({frame.file for frame in frames})
        if doubled:
            return Error(Fault.of(Reason.INVALID, subject, f"{doubled} pictures share the view, light, place, setting and moment of another"))
        beside = matched(frames)
        tracks = () if Side.REFERENCE in sides else grouped((frame.track, frame) for frame in frames).values()
        singles = tuple((frame,) for track in tracks for frame in watched(track))
        comparison = Comparison(
            subject=subject,
            medium=medium,
            study=study,
            matching=msgspec.structs.replace(beside, pairs=tuple(_detailed(beside.pairs, seed))),
            singles=tuple(frame for (frame,) in _detailed(singles, seed)),
            origins={side: evidence.provenance for side, evidence in sides.items()},
            sources={side: evidence.identity for side, evidence in sides.items()},
            anchor=anchor,
            faults=tuple(dict.fromkeys(fault for evidence in sides.values() for fault in evidence.faults)),
            motion={name: max(evidence.motion.get(name, 0.0) for evidence in sides.values()) for name in dict.fromkeys(name for evidence in sides.values() for name in evidence.motion)},
            missing=missing,
            omitted=tuple(item for evidence in sides.values() for item in evidence.omitted),
            rasters={frame.source: path for frame, path in rows},
            cache=str(cache),
        )
        return Ok(msgspec.structs.replace(comparison, controls=tuple(_halves(comparison, seed)) if comparison.real_reference and anchor is None else ()).tried())

    return completed(filled(side, evidence, frame, path) for side, evidence in sides.items() for frame, path in evidence.frames).bind(gathered)


def _detailed[P: tuple[Frame, ...]](views: tuple[P, ...], seed: int, /) -> Iterator[P]:
    """Yields each view with the crops a judge needs of it: none of a still shown whole at its own size, and none where they were drawn beside it."""
    drawn = {msgspec.structs.replace(view[0], crop=0).track for view in views if view[0].crop}
    for view in views:
        first = view[0]
        seen = first.crop or first.moving or first.channel is not None or first.track in drawn or max(first.columns, first.rows) <= WHOLE
        squares = () if seen else details(first.columns, first.rows, TRIALS, seed)
        yield view
        yield from (type(view)(frame.cut((x, y, size, size), (side, side), crop=nth) for frame in view) for nth, (x, y, size) in enumerate(squares, 1) for side in (min(size, CROP),))


def _halves(comparison: Comparison, seed: int, /) -> Iterator[Frame]:
    """Cuts parts of a photograph too small for crops, as a judge is also shown two real pictures of one scale."""
    cropped = {msgspec.structs.replace(other, crop=0).track for _, other in comparison.matched if other.crop}
    small = tuple(other for _, other in comparison.matched if not other.crop and not other.moving and other.channel is None and other.track not in cropped)
    return (frame.cut((x, y, size, size), (size, size), crop=nth) for frame in small[:2] for nth, (x, y, size) in enumerate(crops(frame.columns, frame.rows, 3, seed), 1))


def marked(comparison: Comparison, frame: Frame, at: tuple[int, int], across: int, target: Path, /) -> Outcome[Path]:
    """Writes the neighborhood of a position in a displayed picture with a ring around what a judge located there."""
    (x, y), reach = at, max(across // 2 + 8, 16)
    left, top, size = frame.region(x, y, max(CROP // 2, 2 * (reach + 8)))

    def ringed(codes: Codes, /) -> Codes:
        rows, columns = numpy.ogrid[top : top + size, left : left + size]
        ring = numpy.abs(numpy.hypot(columns - x, rows - y) - reach) < 1.5
        return numpy.where(ring[..., None], numpy.array((255, 0, 255), numpy.uint8), codes)

    return displayed(frame.cut((left, top, size, size), (size, size)), comparison.source(frame)).map(ringed).bind(partial(write_codes, target))
