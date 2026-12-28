"""Standard camera views, channels, forms, and resolutions across media."""

from itertools import product
import math
from typing import Final

import msgspec

from rasm.mahak.rubric.attributes import Attribute
from rasm.mahak.views.lights import Light
from rasm.records.structs import FieldEnum

# --- [VALUES] ---------------------------------------------------------------------------

STILL_SIZE: Final = 3840
WHOLE_SIZE: Final = 1920
CROP_SIZE: Final = 960
SCALE_SPAN: Final = math.sqrt(10.0)

# --- [TYPES] ----------------------------------------------------------------------------


class Form(FieldEnum):
    """Subject geometry before the camera and camera standoff distance as a multiple of longer extent."""

    PANEL = "panel", 8.0
    OBJECT = "object", 3.0

    distance_factor: float


class Channel(FieldEnum):
    """Unlit texture map channel and the attributes it informs."""

    COLOR = "color", (Attribute.COLOR, Attribute.FORMATION)
    ROUGHNESS = "roughness", (Attribute.SHINE, Attribute.FORMATION)
    HEIGHT = "height", (Attribute.RELIEF, Attribute.FORMATION)

    attributes: tuple[Attribute, ...]


class Shot(msgspec.Struct, frozen=True, kw_only=True, rename={"end_width_ratio": "zoom_ratio"}):
    """Width is in meters. A moving camera ends at a fraction of its initial field width."""

    width: float = 0.0
    sheet_repeats: int = 0
    elevation: float | None = 90.0
    form: Form | None = Form.PANEL
    lights: tuple[Light, ...] = ()
    channels: tuple[Channel, ...] = ()
    settings: tuple[str, ...] = ()
    places: int = 1
    seconds: float = 0.0
    rate: float = 0.0
    end_width_ratio: float = 1.0
    light_sweep_deg: float = 0.0
    mirrored: bool = False
    pixels: tuple[int, int] = (STILL_SIZE, STILL_SIZE)

    @property
    def is_overhead(self) -> bool:
        """Whether this shot views a lit surface straight down (or allows an overhead camera)."""
        return bool(self.lights) and self.elevation in {90.0, None}


class View(FieldEnum):
    """Standard evaluation view with the attributes it tests and its shot specification."""

    WALL = "wall", (Attribute.VARIETY, Attribute.BEAUTY), Shot(width=4.0, lights=(Light.OVERCAST, Light.SUN))
    ARM = (
        "arm",
        (Attribute.COLOR, Attribute.LIGHT_WITHIN, Attribute.FORMATION, Attribute.VARIETY, Attribute.HISTORY, Attribute.BEAUTY),
        Shot(width=1.0, lights=(Light.OVERCAST, Light.SUN, Light.TRANSMITTED)),
    )
    HAND = (
        "hand",
        (Attribute.COLOR, Attribute.RELIEF, Attribute.LIGHT_WITHIN, Attribute.FORMATION, Attribute.DETAIL, Attribute.HISTORY),
        Shot(width=0.1, lights=(Light.OVERCAST, Light.RAKING, Light.TRANSMITTED)),
    )
    LOUPE = "loupe", (Attribute.RELIEF, Attribute.LIGHT_WITHIN, Attribute.FORMATION, Attribute.DETAIL), Shot(width=0.01, lights=(Light.OVERCAST, Light.RAKING, Light.TRANSMITTED))
    MICROSCOPE = "microscope", (Attribute.DETAIL,), Shot(width=0.001, lights=(Light.OVERCAST, Light.RAKING), pixels=(STILL_SIZE // 2, STILL_SIZE // 2))
    GRAZING = "grazing", (Attribute.RELIEF, Attribute.SHINE, Attribute.LIGHT_WITHIN, Attribute.HISTORY), Shot(width=1.0, elevation=15.0, lights=(Light.STUDIO, Light.SUN), mirrored=True)
    OBJECT = (
        "object",
        (Attribute.RELIEF, Attribute.SHINE, Attribute.LIGHT_WITHIN, Attribute.BEAUTY),
        Shot(width=0.1, elevation=35.0, form=Form.OBJECT, lights=(Light.STUDIO, Light.SUN, Light.DUSK, Light.TRANSMITTED)),
    )
    MOVING_LIGHT = (
        "moving-light",
        (Attribute.SHINE, Attribute.MOTION, Attribute.HISTORY),
        Shot(width=0.1, lights=(Light.RAKING,), seconds=6.0, rate=60.0, light_sweep_deg=360.0, pixels=(CROP_SIZE, CROP_SIZE)),
    )
    APPROACH = "approach", (Attribute.MOTION,), Shot(width=4.0, lights=(Light.SUN,), seconds=6.0, rate=60.0, end_width_ratio=0.025, pixels=(CROP_SIZE, CROP_SIZE))
    SAMPLES = "samples", (Attribute.VARIETY,), Shot(width=1.0, lights=(Light.OVERCAST,), places=4, pixels=(CROP_SIZE, CROP_SIZE))
    MAPS = "maps", (Attribute.COLOR, Attribute.RELIEF, Attribute.SHINE, Attribute.FORMATION), Shot(width=1.0, channels=tuple(Channel), pixels=(CROP_SIZE, CROP_SIZE))

    SHEET = "sheet", (Attribute.COLOR, Attribute.LIGHT_WITHIN, Attribute.FORMATION, Attribute.VARIETY, Attribute.HISTORY, Attribute.BEAUTY), Shot(sheet_repeats=1, lights=(Light.OVERCAST,))
    TILTED = "tilted", (Attribute.RELIEF, Attribute.SHINE, Attribute.MOTION), Shot(width=0.1, elevation=35.0, lights=(Light.STUDIO,), mirrored=True)
    REPEAT = "repeat", (Attribute.FORMATION, Attribute.VARIETY, Attribute.BEAUTY), Shot(sheet_repeats=3, lights=(Light.OVERCAST,))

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
        Shot(width=0.1, elevation=None, form=None, settings=("",), places=3),
    )

    TAKE = "take", tuple(Attribute), Shot(elevation=None, form=None, settings=("skin", "gray-ramp", "point-light", "moving-edge"), seconds=8.0, rate=24.0, pixels=(STILL_SIZE, 2160))
    RUN = "run", tuple(Attribute), Shot(elevation=None, form=None, settings=("black", "gray", "white", "plate"), rate=60.0, pixels=(STILL_SIZE, 2160))
    STATES = "states", tuple(Attribute), Shot(elevation=None, form=None, settings=tuple(map("-".join, product(("light", "dark"), ("plain", "busy"), ("1x", "2x", "3x")))), rate=60.0)

    attributes: tuple[Attribute, ...]
    shot: Shot
