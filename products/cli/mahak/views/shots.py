"""Standard camera views, channels, forms, and resolutions across media."""

from enum import auto
from functools import partial
from itertools import product
import math
from typing import Final

import msgspec

from rasm.mahak.rubric.attributes import Attribute
from rasm.mahak.views.lights import Light
from rasm.records.structs import FieldEnum

# --- [VALUES] ---------------------------------------------------------------------------

STILL_SIZE: Final = 3840
WHOLE_SIZE: Final = STILL_SIZE // 2
CROP_SIZE: Final = WHOLE_SIZE // 2
SCALE_SPAN: Final = math.sqrt(10.0)

_SURFACE: Final = Attribute.COLOR, Attribute.LIGHT_WITHIN, Attribute.FORMATION, Attribute.VARIETY, Attribute.HISTORY, Attribute.BEAUTY
_TEXTURE: Final = Attribute.RELIEF, Attribute.LIGHT_WITHIN, Attribute.FORMATION, Attribute.DETAIL

# --- [TYPES] ----------------------------------------------------------------------------


class Form(FieldEnum):
    """Subject geometry before the camera and camera standoff distance as a multiple of longer extent."""

    PANEL = auto(), 8.0
    OBJECT = auto(), 3.0

    distance_factor: float


class Channel(FieldEnum):
    """Unlit texture map channel and the attributes it informs."""

    COLOR = auto(), "base_color", "color", (Attribute.COLOR, Attribute.FORMATION)
    ROUGHNESS = auto(), "specular_roughness", "joined_roughness", (Attribute.SHINE, Attribute.FORMATION)
    HEIGHT = auto(), "height", "coat_height", (Attribute.RELIEF, Attribute.FORMATION)

    texture: str
    procedural: str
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


_DETAIL: Final = partial(Shot, pixels=(CROP_SIZE, CROP_SIZE))
_SCENE: Final = partial(Shot, elevation=None, form=None, settings=("",))
_VIDEO: Final = partial(_SCENE, pixels=(STILL_SIZE, STILL_SIZE * 9 // 16))


class View(FieldEnum):
    """Standard evaluation view with the attributes it tests and its shot specification."""

    WALL = auto(), (Attribute.VARIETY, Attribute.BEAUTY), Shot(width=4.0, lights=(Light.OVERCAST, Light.SUN))
    ARM = auto(), _SURFACE, Shot(width=1.0, lights=(Light.OVERCAST, Light.SUN, Light.TRANSMITTED))
    HAND = auto(), (Attribute.COLOR, *_TEXTURE, Attribute.HISTORY), Shot(width=0.1, lights=(Light.OVERCAST, Light.RAKING, Light.TRANSMITTED))
    LOUPE = auto(), _TEXTURE, Shot(width=0.01, lights=(Light.OVERCAST, Light.RAKING, Light.TRANSMITTED))
    MICROSCOPE = auto(), (Attribute.DETAIL,), Shot(width=0.001, lights=(Light.OVERCAST, Light.RAKING), pixels=(WHOLE_SIZE, WHOLE_SIZE))
    GRAZING = auto(), (Attribute.RELIEF, Attribute.SHINE, Attribute.LIGHT_WITHIN, Attribute.HISTORY), Shot(width=1.0, elevation=15.0, lights=(Light.STUDIO, Light.SUN), mirrored=True)
    OBJECT = (
        auto(),
        (Attribute.RELIEF, Attribute.SHINE, Attribute.LIGHT_WITHIN, Attribute.BEAUTY),
        Shot(width=0.1, elevation=35.0, form=Form.OBJECT, lights=(Light.STUDIO, Light.SUN, Light.DUSK, Light.TRANSMITTED)),
    )
    MOVING_LIGHT = "moving-light", (Attribute.SHINE, Attribute.MOTION, Attribute.HISTORY), _DETAIL(width=0.1, lights=(Light.RAKING,), seconds=6.0, rate=60.0, light_sweep_deg=360.0)
    APPROACH = auto(), (Attribute.MOTION,), _DETAIL(width=4.0, lights=(Light.SUN,), seconds=6.0, rate=60.0, end_width_ratio=0.025)
    SAMPLES = auto(), (Attribute.VARIETY,), _DETAIL(width=1.0, lights=(Light.OVERCAST,), places=4)
    MAPS = auto(), tuple(item for item in Attribute if any(item in channel.attributes for channel in Channel)), _DETAIL(width=1.0, channels=tuple(Channel))

    SHEET = auto(), _SURFACE, Shot(sheet_repeats=1, lights=(Light.OVERCAST,))
    TILTED = auto(), (Attribute.RELIEF, Attribute.SHINE, Attribute.MOTION), Shot(width=0.1, elevation=35.0, lights=(Light.STUDIO,), mirrored=True)
    REPEAT = auto(), (Attribute.FORMATION, Attribute.VARIETY, Attribute.BEAUTY), Shot(sheet_repeats=3, lights=(Light.OVERCAST,))

    CAMERA_PATH = "camera-path", tuple(Attribute), _SCENE(seconds=10.0, rate=24.0)
    ESTABLISHING = auto(), tuple(item for item in Attribute if item is Attribute.RELIEF or item in _SURFACE), _SCENE(places=2)
    SUBJECT = auto(), tuple(attribute for attribute in Attribute if attribute is not Attribute.MOTION), _SCENE(places=3)
    CLOSE = auto(), tuple(item for item in Attribute if item not in {Attribute.VARIETY, Attribute.MOTION, Attribute.BEAUTY}), _SCENE(width=0.1, places=3)

    TAKE = auto(), tuple(Attribute), _VIDEO(settings=("skin", "gray-ramp", "point-light", "moving-edge"), seconds=8.0, rate=24.0)
    RUN = auto(), tuple(Attribute), _VIDEO(settings=("black", "gray", "white", "plate"), rate=60.0)
    STATES = auto(), tuple(Attribute), _SCENE(settings=tuple(map("-".join, product(("light", "dark"), ("plain", "busy"), ("1x", "2x", "3x")))), rate=60.0)

    attributes: tuple[Attribute, ...]
    shot: Shot
