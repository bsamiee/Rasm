"""Measures of a kit: our planes against the reference's as multiples of each measure's limit, and what our own picture holds where nothing stands beside it."""

from collections.abc import Mapping
import math
from typing import Final

from rasm.mahak.grading import Channel, Value
from rasm.mahak.kits import Kit, Side
from rasm.rasters.analysis.texture import Measure, Texture

# --- [VALUES] ---------------------------------------------------------------------------

GRADES: Final[Mapping[Measure, tuple[Value, ...]]] = {
    Measure.PALETTE: (Value.COLOR,),
    Measure.TONE_RANGE: (Value.COLOR, Value.BEAUTY),
    Measure.CONTRAST: (Value.DETAIL,),
    Measure.EDGES: (Value.FORMATION,),
    Measure.DIRECTION: (Value.FORMATION,),
    Measure.ECHO: (Value.VARIETY,),
    Measure.GLOSS_LEVEL: (Value.SHINE,),
    Measure.GLOSS_VARIATION: (Value.SHINE,),
    Measure.GLOSS_FOLLOWS_COLOR: (Value.FORMATION, Value.SHINE),
    Measure.RELIEF_SCALE: (Value.RELIEF,),
    Measure.RELIEF_SHAPE: (Value.RELIEF,),
    Measure.RELIEF_FOLLOWS_COLOR: (Value.FORMATION,),
}

# --- [OPERATIONS] -----------------------------------------------------------------------


def texture(kit: Kit, side: Side, /) -> Texture | None:
    """Measures one side of a kit from its planes, or from its first lit frame where it has none, `None` for a side the kit lacks."""
    planes = kit.planes(side)
    color = planes.get(Channel.COLOR, next(kit.colors(side), None))
    return None if color is None else Texture.of(color, roughness=planes.get(Channel.ROUGHNESS), height=planes.get(Channel.HEIGHT))


def measured(kit: Kit, /) -> tuple[Mapping[str, float], Mapping[str, float]]:
    """Returns each measure as a multiple of its limit, named with the values it speaks to, and the statistics of our own picture, each absent where nothing measured it."""
    made, real = texture(kit, Side.OURS), texture(kit, Side.REFERENCE)
    apart = {} if made is None or real is None else made.against(real)
    own = {} if made is None else {"fine detail": made.fine, "tone range": made.tone, "hue spread": made.hue}
    borrowed = {} if made is None else {f"{name} from color": held.borrowed for name, held in ((Channel.ROUGHNESS, made.gloss), (Channel.HEIGHT, made.relief)) if held is not None}
    return {f"{measure} ({''.join(GRADES[measure])})": value / measure.limit for measure, value in apart.items()}, {name: value for name, value in {**own, **borrowed}.items() if math.isfinite(value)}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["GRADES", "measured", "texture"]
