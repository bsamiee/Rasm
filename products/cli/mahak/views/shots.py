"""The views a producer without a picture to follow takes of every medium, each with its scale, camera, lights, settings, count and cadence, and the attributes it shows."""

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
    """What stands in front of the camera: a flat panel, or an object of the form the substance has in use with a broken edge, each with how many times the longer side of its picture a camera that sees it in perspective stands off."""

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
    """What one view shows of a thing and how it is taken where no picture stands opposite.

    `across` is the meters it spans, 0 where the thing's own size or whoever frames it decides, and `whole` how often it
    spans that size. `elevation` is the camera's height above the plane in degrees, None for a camera of its own. It is
    taken once in each of its `lights`, `channels` and `settings`, at `places` places, and a view with none of them has one
    setting without a name. A view with a `rate` is a clip of that many pictures a second and `seconds` long, that ends on
    `closes` of its first width or turns its lamps by `turn` degrees. `mirrored` stands the first lamp where the plane
    mirrors it into the camera, and `pixels` are its columns and rows.
    """

    attributes: tuple[Attribute, ...] = tuple(Attribute)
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
    """A view a thing is judged in, with its shot."""

    # --- [SURFACES]

    WALL = "wall", Shot(across=4.0, lights=(Light.OVERCAST, Light.SUN), attributes=(Attribute.VARIETY, Attribute.BEAUTY))
    ARM = (
        "arm",
        Shot(
            across=1.0,
            lights=(Light.OVERCAST, Light.SUN, Light.TRANSMITTED),
            attributes=(Attribute.COLOR, Attribute.LIGHT_WITHIN, Attribute.FORMATION, Attribute.VARIETY, Attribute.HISTORY, Attribute.BEAUTY),
        ),
    )
    HAND = (
        "hand",
        Shot(
            across=0.1,
            lights=(Light.OVERCAST, Light.RAKING, Light.TRANSMITTED),
            attributes=(Attribute.COLOR, Attribute.RELIEF, Attribute.LIGHT_WITHIN, Attribute.FORMATION, Attribute.DETAIL, Attribute.HISTORY),
        ),
    )
    LOUPE = "loupe", Shot(across=0.01, lights=(Light.OVERCAST, Light.RAKING, Light.TRANSMITTED), attributes=(Attribute.RELIEF, Attribute.LIGHT_WITHIN, Attribute.FORMATION, Attribute.DETAIL))
    MICROSCOPE = "microscope", Shot(across=0.001, lights=(Light.OVERCAST, Light.RAKING), attributes=(Attribute.DETAIL,), pixels=(STILL // 2, STILL // 2))
    GRAZING = ("grazing", Shot(across=1.0, elevation=15.0, lights=(Light.STUDIO, Light.SUN), mirrored=True, attributes=(Attribute.RELIEF, Attribute.SHINE, Attribute.LIGHT_WITHIN, Attribute.HISTORY)))
    OBJECT = (
        "object",
        Shot(
            across=0.1,
            elevation=35.0,
            form=Form.OBJECT,
            lights=(Light.STUDIO, Light.SUN, Light.DUSK, Light.TRANSMITTED),
            attributes=(Attribute.RELIEF, Attribute.SHINE, Attribute.LIGHT_WITHIN, Attribute.BEAUTY),
        ),
    )
    MOVING_LIGHT = (
        "moving-light",
        Shot(across=0.1, lights=(Light.RAKING,), seconds=6.0, rate=60.0, turn=360.0, pixels=(CROP, CROP), attributes=(Attribute.SHINE, Attribute.MOTION, Attribute.HISTORY)),
    )
    APPROACH = "approach", Shot(across=4.0, lights=(Light.SUN,), seconds=6.0, rate=60.0, closes=0.025, pixels=(CROP, CROP), attributes=(Attribute.MOTION,))
    SAMPLES = "samples", Shot(across=1.0, lights=(Light.OVERCAST,), places=4, pixels=(CROP, CROP), attributes=(Attribute.VARIETY,))
    MAPS = "maps", Shot(across=1.0, channels=tuple(Channel), pixels=(CROP, CROP), attributes=(Attribute.COLOR, Attribute.RELIEF, Attribute.SHINE, Attribute.FORMATION))

    # --- [SHEETS]

    SHEET = ("sheet", Shot(whole=1, lights=(Light.OVERCAST,), attributes=(Attribute.COLOR, Attribute.LIGHT_WITHIN, Attribute.FORMATION, Attribute.VARIETY, Attribute.HISTORY, Attribute.BEAUTY)))
    TILTED = "tilted", Shot(across=0.1, elevation=35.0, lights=(Light.STUDIO,), mirrored=True, attributes=(Attribute.RELIEF, Attribute.SHINE, Attribute.MOTION))
    REPEAT = "repeat", Shot(whole=3, lights=(Light.OVERCAST,), attributes=(Attribute.FORMATION, Attribute.VARIETY, Attribute.BEAUTY))

    # --- [SCENES]

    CAMERA_PATH = "camera-path", Shot(elevation=None, form=None, settings=("",), seconds=10.0, rate=24.0)
    ESTABLISHING = (
        "establishing",
        Shot(
            elevation=None,
            form=None,
            settings=("",),
            places=2,
            attributes=(Attribute.COLOR, Attribute.RELIEF, Attribute.LIGHT_WITHIN, Attribute.FORMATION, Attribute.VARIETY, Attribute.HISTORY, Attribute.BEAUTY),
        ),
    )
    SUBJECT = "subject", Shot(elevation=None, form=None, settings=("",), places=3, attributes=tuple(attribute for attribute in Attribute if attribute is not Attribute.MOTION))
    CLOSE = (
        "close",
        Shot(
            across=0.1,
            elevation=None,
            form=None,
            settings=("",),
            places=3,
            attributes=(Attribute.COLOR, Attribute.RELIEF, Attribute.SHINE, Attribute.LIGHT_WITHIN, Attribute.FORMATION, Attribute.DETAIL, Attribute.HISTORY),
        ),
    )

    # --- [CLIPS]

    TAKE = ("take", Shot(elevation=None, form=None, settings=("skin", "gray-ramp", "point-light", "moving-edge"), seconds=8.0, rate=24.0, pixels=(STILL, 2160)))
    RUN = "run", Shot(elevation=None, form=None, settings=("black", "gray", "white", "plate"), rate=60.0, pixels=(STILL, 2160))
    STATES = (
        "states",
        Shot(elevation=None, form=None, settings=tuple(f"{appearance}-{ground}-{scale}x" for appearance, ground, scale in product(("light", "dark"), ("plain", "busy"), (1, 2, 3))), rate=60.0),
    )

    shot: Shot
