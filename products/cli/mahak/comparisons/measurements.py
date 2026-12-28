"""Numbers beside the judges, or before anybody judges: how far the textures of a made thing stand from those of the real one, and which way."""

from collections.abc import Callable, Iterator, Mapping
import math
from pathlib import Path
from typing import Final, override

from expression import Error, Ok
import msgspec
import numpy

from rasm.mahak.comparisons.comparison import Comparison
from rasm.mahak.comparisons.pictures import displayed
from rasm.mahak.rubric.media import Medium
from rasm.mahak.views.frames import Frame
from rasm.mahak.views.lights import Light
from rasm.mahak.views.matching import crops
from rasm.mahak.views.shots import Channel
from rasm.rasters.analysis import texture
from rasm.rasters.analysis.texture import Measure, relative_differences, Texture
from rasm.rasters.color.colorimetry import srgb_eotf
from rasm.records.faults import completed, Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

SMALLEST: Final = 64
SQUARES: Final = 4


READINGS: Final[Mapping[Measure, tuple[Callable[[Texture], float], str, str]]] = {
    Measure.PALETTE: (lambda held: held.chroma_spread, "another palette", "another palette"),
    Measure.TONE_RANGE: (lambda held: held.tone_range, "light and dark too far apart", "light and dark too close"),
    Measure.CONTRAST: (lambda held: float(held.contrast[0].mean()), "too busy", "too even"),
    Measure.EDGES: (lambda held: held.sharpness, "edges too sharp", "edges too soft"),
    Measure.DIRECTION: (lambda held: float(numpy.abs(held.direction).mean()), "runs one way too much", "runs one way too little"),
    Measure.REPETITION: (lambda held: float(held.repetition[1:4].max()), "repeats too much", "repeats too little"),
    Measure.GLOSS_LEVEL: (lambda held: _told(held.gloss, lambda gloss: gloss.quantiles.mean()), "too matte", "too shiny"),
    Measure.GLOSS_VARIATION: (lambda held: _told(held.gloss, lambda gloss: gloss.contrast.mean()), "gloss too uneven", "gloss too even"),
    Measure.GLOSS_FOLLOWS_COLOR: (lambda held: _told(held.gloss, lambda gloss: numpy.abs(gloss.correlation).mean()), "gloss follows color", "gloss ignores color"),
    Measure.RELIEF_SCALE: (lambda held: _told(held.relief, lambda relief: relief.contrast[:3].sum() / relief.contrast.sum()), "relief too fine", "relief too coarse"),
    Measure.RELIEF_SHAPE: (lambda held: _told(held.relief, lambda relief: relief.skewness.mean()), "relief stands out too much", "relief sinks in too much"),
    Measure.RELIEF_FOLLOWS_COLOR: (lambda held: _told(held.relief, lambda relief: numpy.abs(relief.correlation).mean()), "relief follows color", "relief ignores color"),
}

# --- [TYPES] ----------------------------------------------------------------------------


class Measurement(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """How far a thing stands from what is beside it before anybody judged it, with what a grade of it would lack.

    `measures` are over what two parts of the reference differ by, `readings` say which way each lies and `command` has it judged.
    """

    subject: str
    medium: Medium
    study: str
    digest: str
    scope: str = ""
    measures: Mapping[str, float] = {}
    readings: Mapping[str, str] = {}
    lacking: tuple[str, ...] = ()
    evidence: str = ""
    command: str = ""

    @classmethod
    def of(cls, comparison: Comparison, command: str, /) -> "Measurement":
        """Reads what a comparison was measured by, the furthest first, with the command that has it judged."""
        return cls(
            subject=comparison.subject,
            medium=comparison.medium,
            study=comparison.study,
            digest=comparison.digest,
            scope=comparison.coverage.scope,
            measures=dict(sorted(comparison.measures.items(), key=lambda held: held[1], reverse=True)),
            readings=comparison.readings,
            lacking=(*comparison.faults, *comparison.coverage.lacking, *comparison.omitted),
            evidence=str(Comparison.account(comparison.folder).path),
            command=command,
        )

    @override
    def __str__(self) -> str:
        apart = tuple(f"{self.readings.get(measure, measure)} ({value:.1f})" for measure, value in self.measures.items() if value > 1.0)
        within = tuple(measure for measure, value in self.measures.items() if value <= 1.0)
        return "\n  ".join(
            filter(
                None,
                (
                    f"{self.subject}: not judged",
                    f"stands apart: {', '.join(apart)}, where two parts of the reference differ by 1" if apart else "",
                    f"no further than the reference from itself: {', '.join(within)}" if within else "",
                    "numbers find faults and pass nothing" if self.measures else "nothing measured, as both sides share no flat picture of an even or sunny light",
                    self.scope,
                    *(f"still needs: {item}" for item in self.lacking),
                    str(Path(self.evidence).parent),
                    f"`{self.command}` has it judged",
                ),
            )
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def measured(comparison: Comparison, /) -> Comparison:
    """Measures the textures of both sides over every flat crop they share, and over squares of a picture too small for crops, one in memory at a time.

    Returns:
        Comparison with how far the candidate stands from the reference in each measure, over what tells the reference's own crops apart, which way it lies, and what the candidate's crops hold themselves. Crops that cannot be measured keep nobody from judging, and are named among what is left out.
    """
    cropped = {msgspec.structs.replace(own, crop=0).track for own, _ in comparison.matched if own.crop}
    pairs = tuple(
        cut
        for pair in comparison.matched
        if comparison.medium is Medium.MATERIAL
        and not comparison.faults
        and (pair[0].crop or pair[0].track not in cropped)
        and pair[0].channel is None
        and pair[0].pitch is not None
        and pair[0].light in {None, Light.OVERCAST, Light.SUN}
        for cut in ((pair,) if pair[0].crop else _squares(pair, comparison.seed))
        if min(frame.resolution or 0 for frame in cut) >= SMALLEST
    )

    def held(frame: Frame, /) -> Outcome[Texture]:
        folder = comparison.source(frame).parent
        planes = {channel: numpy.load(file, mmap_mode="r") for channel in Channel if frame.bounds is None and (file := folder / f"{channel}.npy").is_file()}
        match planes:
            case {Channel.COLOR: color}:
                return Ok(Texture.of(color, roughness=planes.get(Channel.ROUGHNESS), height=planes.get(Channel.HEIGHT)))
            case _:
                return displayed(frame, comparison.source(frame)).map(lambda codes: Texture.of(srgb_eotf(codes / 255.0)))

    def compared(textures: tuple[Texture, ...], /) -> Comparison:
        made, real = textures[::2], textures[1::2]
        kept = {"fine detail": (own.sharpness for own in made), "tone range": (own.tone_range for own in made), "hue spread": (own.chroma_spread for own in made)}
        apart = {measure: value for measure, value in relative_differences(made, real).items() if math.isfinite(value)}
        return msgspec.structs.replace(
            comparison,
            measures={str(measure): value for measure, value in apart.items()},
            readings={str(measure): reading for measure in apart if (reading := read(measure, made, real))},
            statistics={name: value for name, values in kept.items() if math.isfinite(value := float(numpy.median(tuple(values))))},
        )

    try:
        found = completed(held(frame) for pair in pairs for frame in pair).map(compared) if pairs else Ok(comparison)
    except (OSError, ValueError) as error:
        found = Error(Fault.of(Reason.UNREADABLE, "a crop to measure", error))
    return found.default_with(lambda faults: msgspec.structs.replace(comparison, omitted=(*comparison.omitted, *(f"measures: {fault.message}" for fault in faults))))


def read(measure: Measure, made: tuple[Texture, ...], real: tuple[Texture, ...], /) -> str:
    """Says in a word which way the crops of a made thing lie from those of the real one, or nothing where neither holds what tells it."""
    told, more, less = READINGS[measure]
    own, other = (float(numpy.median(tuple(map(told, held)))) for held in (made, real))
    return more if own > other else less if own <= other else ""


def _squares(pair: tuple[Frame, Frame], seed: int, /) -> Iterator[tuple[Frame, Frame]]:
    """Cuts a picture a judge sees whole into squares at the same places of both sides, as two of one side show how far it differs from itself."""
    own, other = pair
    for x, y, size in crops(own.columns, own.rows, SQUARES, seed):
        yield own.cut((x, y, size, size), (size, size)), other.cut((x, y, size, size), (size, size))


def _told(channel: texture.Channel | None, statistic: Callable[[texture.Channel], float], /) -> float:
    """One number of a map, nothing measured where a crop has none."""
    return math.nan if channel is None else float(statistic(channel))
