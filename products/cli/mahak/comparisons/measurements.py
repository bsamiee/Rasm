"""Numbers beside the judges: how far the textures of a made thing stand from those of the real one."""

from collections.abc import Mapping
from typing import Final

from expression import Error, Ok
import numpy

from rasm.mahak.comparisons.comparison import Comparison
from rasm.mahak.comparisons.pictures import displayed
from rasm.mahak.rubric.media import Medium
from rasm.mahak.views.frames import Frame
from rasm.mahak.views.lights import Light
from rasm.mahak.views.shots import Channel
from rasm.rasters.analysis.texture import relative_differences, Texture
from rasm.rasters.color.colorimetry import srgb_eotf
from rasm.records.faults import completed, Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

SMALLEST: Final = 64

# --- [OPERATIONS] -----------------------------------------------------------------------


def measured(comparison: Comparison, /) -> Outcome[tuple[Mapping[str, float], Mapping[str, float]]]:
    """Measures the textures of both sides over every flat crop they share, one crop in memory at a time.

    Returns:
        How far the candidate stands from the reference in each measure, over what tells the reference's own crops apart, and what the candidate's crops hold themselves.
    """
    pairs = tuple(
        pair
        for pair in comparison.matched
        if comparison.medium is Medium.MATERIAL
        and not comparison.faults
        and pair[0].crop
        and pair[0].channel is None
        and pair[0].pitch is not None
        and pair[0].light in {None, Light.OVERCAST, Light.SUN}
        and min(frame.resolution or 0 for frame in pair) >= SMALLEST
    )

    def texture(frame: Frame, /) -> Outcome[Texture]:
        folder = comparison.source(frame).parent
        planes = {channel: numpy.load(file, mmap_mode="r") for channel in Channel if frame.bounds is None and (file := folder / f"{channel}.npy").is_file()}
        match planes:
            case {Channel.COLOR: color}:
                return Ok(Texture.of(color, roughness=planes.get(Channel.ROUGHNESS), height=planes.get(Channel.HEIGHT)))
            case _:
                return displayed(frame, comparison.source(frame)).map(lambda codes: Texture.of(srgb_eotf(codes / 255.0)))

    def compared(textures: tuple[Texture, ...], /) -> tuple[Mapping[str, float], Mapping[str, float]]:
        made, real = textures[::2], textures[1::2]
        own = {"fine detail": [held.sharpness for held in made], "tone range": [held.tone_range for held in made], "hue spread": [held.chroma_spread for held in made]}
        return {str(measure): value for measure, value in relative_differences(made, real).items()}, {name: float(numpy.median(values)) for name, values in own.items()}

    try:
        return completed(texture(frame) for pair in pairs for frame in pair).map(compared) if pairs else Ok(({}, {}))
    except (OSError, ValueError) as error:
        return Error(Fault.of(Reason.UNREADABLE, comparison.subject, error))
