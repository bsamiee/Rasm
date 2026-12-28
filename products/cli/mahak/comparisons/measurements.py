"""Numbers beside the judges, or before anybody judges: how far the textures of a made thing stand from those of the real one, and which way."""

from collections.abc import Mapping
import copy
from functools import partial
from itertools import chain
import math
from typing import Final

from expression import Ok
import numpy
from numpy.typing import NDArray

from rasm.mahak.comparisons.comparison import Comparison, uncropped
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import displayed
from rasm.mahak.views.frames import Frame
from rasm.mahak.views.lights import Light
from rasm.mahak.views.matching import crops, cut_alike
from rasm.mahak.views.shots import Channel
from rasm.rasters.analysis.texture import Measure, relative_differences, Texture
from rasm.rasters.color.colorimetry import srgb_eotf
from rasm.records.faults import completed, keyed, Outcome
from rasm.records.files import read_with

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

# --- [OPERATIONS] -----------------------------------------------------------------------


def measured(comparison: Comparison, /) -> Comparison:
    """Measures the textures of both sides over every flat crop they share, and over squares of a picture too small for crops, one in memory at a time.

    Returns:
        Comparison with how far the candidate stands from the reference in each measure, over what tells the reference's own crops apart, which way it lies, and what the candidate's crops hold themselves. Crops that cannot be measured keep nobody from judging, and are named among what is left out.
    """
    flat = tuple(
        pair
        for pair in comparison.matching.pairs
        if comparison.medium is Medium.MATERIAL and not comparison.faults and pair[0].channel is None and pair[0].pitch is not None and pair[0].light in {"", Light.OVERCAST, Light.SUN}
    )
    squares = (cut_alike(pair, crops(pair[0].columns, pair[0].rows, 4, comparison.seed)) for pair in uncropped(flat))
    pairs = tuple(cut for cut in chain((pair for pair in flat if pair[0].crop), *squares) if min(frame.resolution for frame in cut) >= 64)

    def held(frame: Frame, /) -> Outcome[Texture]:
        folder = comparison.source(frame).parent
        files = ((channel, folder / f"{channel}.npy") for channel in Channel if frame.bounds is None)
        return keyed((channel, read_with(partial(numpy.load, mmap_mode="r"), file)) for channel, file in files if file.is_file()).bind(partial(texture, frame))

    def texture(frame: Frame, planes: Mapping[Channel, NDArray[numpy.float32]], /) -> Outcome[Texture]:
        match planes:
            case {Channel.COLOR: color}:
                return Ok(Texture.of(color, roughness=planes.get(Channel.ROUGHNESS), height=planes.get(Channel.HEIGHT)))
            case _:
                return displayed(frame, comparison.source(frame)).map(lambda codes: Texture.of(srgb_eotf(codes / 255.0)))

    def compared(textures: tuple[Texture, ...], /) -> Comparison:
        made = textures[::2]
        apart = relative_differences(made, textures[1::2])
        told = ("fine detail", Measure.EDGES), ("tone range", Measure.TONE_RANGE), ("hue spread", Measure.PALETTE)
        kept = {name: float(numpy.median([patch.value(measure) for patch in made])) for name, measure in told}
        return copy.replace(
            comparison,
            measures={str(measure): abs(value) for measure, value in apart.items()},
            readings={str(measure): READINGS[measure][value < 0.0] for measure, value in apart.items()},
            statistics={name: value for name, value in kept.items() if math.isfinite(value)},
        )

    found = completed(held(frame) for pair in pairs for frame in pair).map(compared) if pairs else Ok(comparison)
    return found.default_with(lambda faults: copy.replace(comparison, omitted=(*comparison.omitted, *(f"measures: {fault.message}" for fault in faults))))
