"""The views a producer without a picture to follow takes of every medium."""

from itertools import product
import math
from typing import Final

import msgspec

from rasm.mahak.rubric.attributes import Attribute
from rasm.mahak.views.lights import Light
from rasm.records.structs import FieldEnum

# --- [VALUES] ---------------------------------------------------------------------------

STILL: Final = 3840
WHOLE: Final = 1920
CROP: Final = 960
SPAN: Final = math.sqrt(10.0)

# --- [TYPES] ----------------------------------------------------------------------------


class Form(FieldEnum):
    """What stands before the camera: a flat panel, or an object as the substance is used with a broken edge, and how many times its picture's longer side a camera in perspective stands off."""

    PANEL = "panel", 8.0
    OBJECT = "object", 3.0

    away: float


class Channel(FieldEnum):
    """One map the maps view shows, without light, with the attributes it can show."""

    COLOR = "color", (Attribute.COLOR, Attribute.FORMATION)
    ROUGHNESS = "roughness", (Attribute.SHINE, Attribute.FORMATION)
    HEIGHT = "height", (Attribute.RELIEF, Attribute.FORMATION)

    attributes: tuple[Attribute, ...]


class Shot(msgspec.Struct, frozen=True, kw_only=True):
    """How a view is taken where no picture stands opposite.

    `across` is the meters it spans, 0 where the thing's own size, `whole` times, or whoever frames it decides. `elevation` is
    the camera's height above the plane in degrees, None for a camera of its own. It is taken once in each of its `lights`,
    `channels` and `settings` at `places` places. One with a `rate` is a clip that ends on `closes` of its first width or
    turns its lamps by `turn` degrees. `mirrored` stands the first lamp where the plane mirrors it into the camera.
    """

    across: float = 0.0
    whole: int = 0
    elevation: float | None = 90.0
    form: Form | None = Form.PANEL
    lights: tuple[Light, ...] = ()
    channels: tuple[Channel, ...] = ()
    settings: tuple[str, ...] = ()
    places: int = 1
    seconds: float = 0.0
    rate: float = 0.0
    closes: float = 1.0
    turn: float = 0.0
    mirrored: bool = False
    pixels: tuple[int, int] = (STILL, STILL)

    @property
    def square(self) -> bool:
        """Whether its camera looks straight down on a lit surface, as one does that nobody says more of."""
        return bool(self.lights) and self.elevation in {90.0, None}


class View(FieldEnum):
    """A view a thing is judged in, with the attributes it shows and its shot."""

    WALL = "wall", (Attribute.VARIETY, Attribute.BEAUTY), Shot(across=4.0, lights=(Light.OVERCAST, Light.SUN))
    ARM = (
        "arm",
        (Attribute.COLOR, Attribute.LIGHT_WITHIN, Attribute.FORMATION, Attribute.VARIETY, Attribute.HISTORY, Attribute.BEAUTY),
        Shot(across=1.0, lights=(Light.OVERCAST, Light.SUN, Light.TRANSMITTED)),
    )
    HAND = (
        "hand",
        (Attribute.COLOR, Attribute.RELIEF, Attribute.LIGHT_WITHIN, Attribute.FORMATION, Attribute.DETAIL, Attribute.HISTORY),
        Shot(across=0.1, lights=(Light.OVERCAST, Light.RAKING, Light.TRANSMITTED)),
    )
    LOUPE = "loupe", (Attribute.RELIEF, Attribute.LIGHT_WITHIN, Attribute.FORMATION, Attribute.DETAIL), Shot(across=0.01, lights=(Light.OVERCAST, Light.RAKING, Light.TRANSMITTED))
    MICROSCOPE = "microscope", (Attribute.DETAIL,), Shot(across=0.001, lights=(Light.OVERCAST, Light.RAKING), pixels=(STILL // 2, STILL // 2))
    GRAZING = "grazing", (Attribute.RELIEF, Attribute.SHINE, Attribute.LIGHT_WITHIN, Attribute.HISTORY), Shot(across=1.0, elevation=15.0, lights=(Light.STUDIO, Light.SUN), mirrored=True)
    OBJECT = (
        "object",
        (Attribute.RELIEF, Attribute.SHINE, Attribute.LIGHT_WITHIN, Attribute.BEAUTY),
        Shot(across=0.1, elevation=35.0, form=Form.OBJECT, lights=(Light.STUDIO, Light.SUN, Light.DUSK, Light.TRANSMITTED)),
    )
    MOVING_LIGHT = "moving-light", (Attribute.SHINE, Attribute.MOTION, Attribute.HISTORY), Shot(across=0.1, lights=(Light.RAKING,), seconds=6.0, rate=60.0, turn=360.0, pixels=(CROP, CROP))
    APPROACH = "approach", (Attribute.MOTION,), Shot(across=4.0, lights=(Light.SUN,), seconds=6.0, rate=60.0, closes=0.025, pixels=(CROP, CROP))
    SAMPLES = "samples", (Attribute.VARIETY,), Shot(across=1.0, lights=(Light.OVERCAST,), places=4, pixels=(CROP, CROP))
    MAPS = "maps", (Attribute.COLOR, Attribute.RELIEF, Attribute.SHINE, Attribute.FORMATION), Shot(across=1.0, channels=tuple(Channel), pixels=(CROP, CROP))

    SHEET = "sheet", (Attribute.COLOR, Attribute.LIGHT_WITHIN, Attribute.FORMATION, Attribute.VARIETY, Attribute.HISTORY, Attribute.BEAUTY), Shot(whole=1, lights=(Light.OVERCAST,))
    TILTED = "tilted", (Attribute.RELIEF, Attribute.SHINE, Attribute.MOTION), Shot(across=0.1, elevation=35.0, lights=(Light.STUDIO,), mirrored=True)
    REPEAT = "repeat", (Attribute.FORMATION, Attribute.VARIETY, Attribute.BEAUTY), Shot(whole=3, lights=(Light.OVERCAST,))

    CAMERA_PATH = "camera-path", tuple(Attribute), Shot(elevation=None, form=None, settings=("",), seconds=10.0, rate=24.0)
    ESTABLISHING = (
        "establishing",
        (Attribute.COLOR, Attribute.RELIEF, Attribute.LIGHT_WITHIN, Attribute.FORMATION, Attribute.VARIETY, Attribute.HISTORY, Attribute.BEAUTY),
        Shot(elevation=None, form=None, settings=("",), places=2),
    )
    SUBJECT = "subject", tuple(attribute for attribute in Attribute if attribute is not Attribute.MOTION), Shot(elevation=None, form=None, settings=("",), places=3)
    CLOSE = (
        "close",
        (Attribute.COLOR, Attribute.RELIEF, Attribute.SHINE, Attribute.LIGHT_WITHIN, Attribute.FORMATION, Attribute.DETAIL, Attribute.HISTORY),
        Shot(across=0.1, elevation=None, form=None, settings=("",), places=3),
    )

    TAKE = "take", tuple(Attribute), Shot(elevation=None, form=None, settings=("skin", "gray-ramp", "point-light", "moving-edge"), seconds=8.0, rate=24.0, pixels=(STILL, 2160))
    RUN = "run", tuple(Attribute), Shot(elevation=None, form=None, settings=("black", "gray", "white", "plate"), rate=60.0, pixels=(STILL, 2160))
    STATES = "states", tuple(Attribute), Shot(elevation=None, form=None, settings=tuple(map("-".join, product(("light", "dark"), ("plain", "busy"), ("1x", "2x", "3x")))), rate=60.0)

    attributes: tuple[Attribute, ...]
    shot: Shot
