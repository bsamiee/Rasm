"""A comparison: every frame of both sides at one scale and crop, the trials made of them and what is still missing."""

from collections.abc import Mapping
from functools import cached_property, partial
from pathlib import Path

from expression import Error, Ok
import msgspec
import numpy

from rasm.mahak.comparisons.pairs import independent, Pair, Role, trials
from rasm.mahak.comparisons.pictures import Codes, displayed
from rasm.mahak.rubric.attributes import TRIALS
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import Anchor, Evidence, Provenance, Route
from rasm.mahak.views.coverage import missing, opposed
from rasm.mahak.views.frames import Frame, Side
from rasm.mahak.views.lights import Light
from rasm.mahak.views.shots import Channel, CROP, View
from rasm.mahak.views.windows import crops
from rasm.rasters.analysis.texture import multiples, Texture
from rasm.rasters.color.colorimetry import srgb_eotf
from rasm.rasters.files.images import write_codes
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.files import atomic_write
from rasm.records.hashes import content_hash, file_hash

# --- [TYPES] ----------------------------------------------------------------------------


class Comparison(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Every frame and setting that can support a grade, with the source of each.

    `rasters` names the file of each source by its content, and `cache` the folder private evidence is written to.
    Neither is part of its identity.
    """

    subject: str
    medium: Medium
    study: str
    seed: int
    frames: tuple[Frame, ...]
    origins: Mapping[Side, Provenance]
    sources: Mapping[Side, str]
    thickness: float | None = None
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

    # --- [FRAMES]

    @cached_property
    def pictures(self) -> Mapping[str, Frame]:
        """The frame behind each picture name."""
        return {frame.file: frame for frame in self.frames}

    @cached_property
    def matched(self) -> tuple[tuple[Frame, Frame], ...]:
        """Candidate and reference frames that stand beside each other at one scale, light, crop and exposure."""
        return opposed(self.frames)

    @cached_property
    def views(self) -> tuple[tuple[Frame, ...], ...]:
        """The matched sides of each view, or a single side for an unopposed subject."""
        return self.matched if Side.REFERENCE in self.origins else tuple((frame,) for frame in self.frames)

    @cached_property
    def neutral(self) -> tuple[Frame, ...]:
        """Both sides of one plain still in random order, by which a stranger names the substance."""
        stills = tuple(pair for pair in self.views if self.medium is Medium.MATERIAL and not pair[0].crop and not pair[0].moving and pair[0].channel is None)
        first = next((pair for pair in stills if pair[0].view in {None, View.ARM} and pair[0].light in {None, Light.OVERCAST}), next(iter(stills), ()))
        return tuple(first[at] for at in self.draw("recognition").permutation(len(first)))

    def source(self, frame: Frame, /) -> Path:
        """The file behind a frame or any cut of it."""
        return Path(self.rasters[frame.source])

    def draw(self, purpose: str, /) -> numpy.random.Generator:
        """A random stream of its own for one purpose of this study."""
        return numpy.random.default_rng(int.from_bytes(content_hash(Comparison, self.digest, self.study, purpose)))

    # --- [EVIDENCE]

    @property
    def real_reference(self) -> bool:
        """Whether the opposite side is identified as the real thing, by a photograph or by what its medium accepts in place of one."""
        reference = self.origins.get(Side.REFERENCE)
        return reference is not None and reference.identified and (reference.route is Route.PHOTOGRAPH or (reference.route is Route.SCAN and self.medium.digitized))

    @cached_property
    def independent(self) -> int:
        """Test pairs in which neither side shows a sample an earlier one has shown, which is what their count proves."""
        tests = (pair for pair in self.pairs if pair.role is Role.TEST)
        return independent(tuple(self.pictures[file] for file in sorted((pair.left, pair.right), key=lambda file: self.pictures[file].side)) for pair in tests)

    @cached_property
    def coverage(self) -> tuple[str, ...]:
        """Names what a complete study of this medium still lacks on either side."""
        tones = {key: {origin.settings[key] for origin in self.origins.values() if key in origin.settings} for key in ("gamma", "look", "view_transform")}
        return (*missing(self.medium, self.frames, thickness=self.thickness), *(f"{key} differs, {' and '.join(sorted(held))}" for key, held in tones.items() if len(held) > 1))

    def measured(self) -> Outcome[tuple[Mapping[str, float], Mapping[str, float]]]:
        """Measures the textures of both sides over every flat crop they share, one crop in memory at a time.

        Returns:
            How far the candidate stands from the reference in each measure, over what tells the reference's own crops apart, and what the candidate's crops hold themselves.
        """
        pairs = tuple(
            pair
            for pair in self.matched
            if self.medium is Medium.MATERIAL
            and not self.faults
            and pair[0].crop
            and pair[0].channel is None
            and pair[0].pitch is not None
            and pair[0].light in {None, Light.OVERCAST, Light.SUN}
            and min(frame.resolution or 0 for frame in pair) >= 64
        )

        def texture(frame: Frame, /) -> Outcome[Texture]:
            folder = self.source(frame).parent
            planes = {channel: numpy.load(file, mmap_mode="r") for channel in Channel if frame.bounds is None and (file := folder / f"{channel}.npy").is_file()}
            match planes:
                case {Channel.COLOR: color}:
                    return Ok(Texture.of(color, roughness=planes.get(Channel.ROUGHNESS), height=planes.get(Channel.HEIGHT)))
                case _:
                    return displayed(frame, self.source(frame)).map(lambda codes: Texture.of(srgb_eotf(codes / 255.0)))

        def compared(textures: tuple[Texture, ...], /) -> tuple[Mapping[str, float], Mapping[str, float]]:
            made, real = textures[::2], textures[1::2]
            own = {"fine detail": [held.fine for held in made], "tone range": [held.tone for held in made], "hue spread": [held.hue for held in made]}
            return {str(measure): value for measure, value in multiples(made, real).items()}, {name: float(numpy.median(values)) for name, values in own.items()}

        try:
            return completed(texture(frame) for pair in pairs for frame in pair).map(compared) if pairs else Ok(({}, {}))
        except (OSError, ValueError) as error:
            return Error(Fault.of(Reason.UNREADABLE, self.subject, error))


# --- [OPERATIONS] -----------------------------------------------------------------------


def assembled(
    subject: str, medium: Medium, study: str, seed: int, sides: Mapping[Side, Evidence], /, *, cache: Path, anchor: Anchor | None = None, missing: str = "", thickness: float | None = None
) -> Outcome[Comparison]:
    """Brings the frames of both sides to the scale and crop they share, cuts both at the same places and shuffles the trials.

    Args:
        subject: Name of the candidate.
        medium: What it is graded as.
        study: Study the trials belong to.
        seed: Seed of the places crops are cut at.
        sides: What each side acquired.
        cache: Folder private evidence is written to.
        anchor: Loss a candidate made from a real original shows.
        missing: What the subject is known to lack.
        thickness: Meters light crosses in a substance that passes it.

    Returns:
        Comparison, with its account in `comparison.json` of its folder, or `INVALID` where two pictures of one side answer to one name.
    """

    def filled(side: Side, evidence: Evidence, frame: Frame, path: Path, /) -> Outcome[tuple[Frame, str]]:
        drawn = {} if frame.source else {"bounds": None}
        source = Ok(frame.source) if frame.source else file_hash(path).map(bytes.hex)
        return source.map(lambda held: (msgspec.structs.replace(frame, side=side, source=held, content=frame.content or held, specimen=frame.specimen or evidence.identity, **drawn), str(path)))

    def neighborhoods(group: tuple[Frame, ...], /, *, drawn: bool) -> tuple[Frame, ...]:
        first = group[0]
        native = first.columns // CROP * (first.rows // CROP)
        count = min(TRIALS, native if first.view is not None else native or 4)
        whole = first.crop or first.moving or first.channel is not None or (first.view is None and drawn) or (first.view is not None and min(first.columns, first.rows) < 2 * CROP)
        squares = () if whole else tuple(enumerate(crops(first.columns, first.rows, count, seed), 1))
        return (*group, *(frame.cut((x, y, size, size), (size, size), crop=nth) for nth, (x, y, size) in squares for frame in group))

    def gathered(rows: tuple[tuple[Frame, str], ...], /) -> Outcome[Comparison]:
        frames = tuple(frame for frame, _ in rows)
        doubled = len(frames) - len({frame.file for frame in frames})
        if doubled:
            return Error(Fault.of(Reason.INVALID, subject, f"{doubled} pictures share the view, light, place, setting and moment of another"))
        groups = opposed(frames) if Side.REFERENCE in sides else tuple((frame,) for frame in frames)
        drawn = any(frame.view is None and frame.crop for frame in frames)
        shared = {frame.file: frame for group in groups for frame in neighborhoods(group, drawn=drawn)}
        comparison = Comparison(
            subject=subject,
            medium=medium,
            study=study,
            seed=seed,
            frames=(*shared.values(), *(frame for frame in frames if frame.file not in shared)),
            origins={side: evidence.provenance for side, evidence in sides.items()},
            sources={side: evidence.identity for side, evidence in sides.items()},
            thickness=thickness,
            anchor=anchor,
            faults=tuple(dict.fromkeys(fault for evidence in sides.values() for fault in evidence.faults)),
            motion={name: max(evidence.motion.get(name, 0.0) for evidence in sides.values()) for name in dict.fromkeys(name for evidence in sides.values() for name in evidence.motion)},
            missing=missing,
            omitted=tuple(item for evidence in sides.values() for item in evidence.omitted),
            rasters={frame.source: path for frame, path in rows},
            cache=str(cache),
        )
        whole = msgspec.structs.replace(comparison, pairs=trials(comparison.matched, comparison.draw("trials"), real=comparison.real_reference))
        return atomic_write(whole.folder / "comparison.json", msgspec.json.encode(whole)).map(lambda _: whole)

    return completed(filled(side, evidence, frame, path) for side, evidence in sides.items() for frame, path in evidence.frames).bind(gathered)


def marked(comparison: Comparison, frame: Frame, at: tuple[int, int], across: int, target: Path, /) -> Outcome[Path]:
    """Writes the neighborhood of a position in a displayed picture with a ring around what a judge located there."""
    (x, y), reach = at, max(across // 2 + 8, 16)
    left, top, size = frame.region(x, y, max(CROP // 2, 2 * (reach + 8)))

    def ringed(codes: Codes, /) -> Codes:
        rows, columns = numpy.ogrid[top : top + size, left : left + size]
        ring = numpy.abs(numpy.hypot(columns - x, rows - y) - reach) < 1.5
        return numpy.where(ring[..., None], numpy.array((255, 0, 255), numpy.uint8), codes)

    return displayed(frame.cut((left, top, size, size), (size, size)), comparison.source(frame)).map(ringed).bind(partial(write_codes, target))
