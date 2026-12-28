"""The views a producer without a picture to follow takes of every medium, each with its scale, camera, lights, settings, count and cadence, and the attributes it shows."""

from enum import auto, StrEnum
from itertools import product
import math
from typing import Annotated, Final, Literal

import msgspec

from rasm.mahak.rubric.attributes import Attribute
from rasm.mahak.views.lights import Light, Rig
from rasm.records.fields import Finite, NonNegative, Positive
from rasm.records.structs import FieldEnum

# --- [VALUES] ---------------------------------------------------------------------------

STILL: Final = 3840
WHOLE: Final = 1920
CROP: Final = 960
SPAN: Final = math.sqrt(10.0)

# --- [TYPES] ----------------------------------------------------------------------------


class Form(StrEnum):
    """What stands in front of the camera: a flat panel, or an object of the form the substance has in use with a broken edge."""

    PANEL = auto()
    OBJECT = auto()


class Channel(FieldEnum):
    """One map the maps view shows, without light, with the attributes it can show."""

    COLOR = "color", (Attribute.COLOR, Attribute.FORMATION)
    ROUGHNESS = "roughness", (Attribute.SHINE, Attribute.FORMATION)
    HEIGHT = "height", (Attribute.RELIEF, Attribute.FORMATION)

    attributes: tuple[Attribute, ...]


class Scale(StrEnum):
    """How the width of a picture is known: by a person, a file beside it or an instrument, from the lens and focus of its camera, or by nobody."""

    STATED = auto()
    ESTIMATED = auto()
    ASSUMED = auto()


class Shot(msgspec.Struct, frozen=True, kw_only=True):
    """What one view shows of a thing and how it is taken where no picture stands opposite.

    `across` is the meters it spans, `whole` how often it spans the thing's own size in their place, and neither
    leaves the scale to whoever frames it. `elevation` is the camera's height above the plane in degrees, None for
    a camera of its own. It is taken once in each of its `lights`, `channels` and `settings`, at `places` places.
    A view with a `rate` is a clip of that many pictures a second and `seconds` long, that closes in to `closes`
    meters across or turns its lamps by `turn` degrees. `mirrored` stands the first lamp where the plane mirrors it
    into the camera, and `pixels` are its columns and rows.
    """

    attributes: tuple[Attribute, ...] = tuple(Attribute)
    across: float | None = None
    whole: int = 0
    elevation: float | None = 90.0
    form: Form | None = Form.PANEL
    lights: tuple[Light, ...] = ()
    channels: tuple[Channel, ...] = ()
    settings: tuple[str, ...] = ()
    places: int = 1
    seconds: float = 0.0
    rate: float | None = None
    closes: float | None = None
    turn: float = 0.0
    mirrored: bool = False
    pixels: tuple[int, int] = (STILL, STILL)

    @property
    def square(self) -> bool:
        """Whether its camera looks straight down on a lit surface."""
        return bool(self.lights) and self.elevation == 90.0

    def closing(self, share: float, end: float | None = None, /) -> float:
        """Share of its first width a clip still spans once a share of it has passed, by equal steps of scale down to a stated `end` or that of the view."""
        last = end if end is not None else self.closes / self.across if self.closes is not None and self.across is not None else 1.0
        return math.pow(last, share)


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
            across=0.1, elevation=35.0, form=Form.OBJECT, lights=(Light.STUDIO, Light.SUN, Light.TRANSMITTED), attributes=(Attribute.RELIEF, Attribute.SHINE, Attribute.LIGHT_WITHIN, Attribute.BEAUTY)
        ),
    )
    MOVING_LIGHT = (
        "moving-light",
        Shot(across=0.1, lights=(Light.RAKING,), seconds=6.0, rate=60.0, turn=360.0, pixels=(CROP, CROP), attributes=(Attribute.SHINE, Attribute.MOTION, Attribute.HISTORY)),
    )
    APPROACH = "approach", Shot(across=4.0, lights=(Light.SUN,), seconds=6.0, rate=60.0, closes=0.1, pixels=(CROP, CROP), attributes=(Attribute.MOTION,))
    SAMPLES = "samples", Shot(across=1.0, lights=(Light.OVERCAST,), places=4, pixels=(CROP, CROP), attributes=(Attribute.VARIETY,))
    MAPS = "maps", Shot(across=1.0, channels=tuple(Channel), pixels=(CROP, CROP), attributes=(Attribute.COLOR, Attribute.RELIEF, Attribute.SHINE, Attribute.FORMATION))

    # --- [SHEETS]

    SHEET = ("sheet", Shot(whole=1, lights=(Light.OVERCAST,), attributes=(Attribute.COLOR, Attribute.LIGHT_WITHIN, Attribute.FORMATION, Attribute.VARIETY, Attribute.HISTORY, Attribute.BEAUTY)))
    TILTED = "tilted", Shot(across=0.1, elevation=35.0, lights=(Light.STUDIO,), mirrored=True, attributes=(Attribute.RELIEF, Attribute.SHINE, Attribute.MOTION))
    REPEAT = "repeat", Shot(whole=3, lights=(Light.OVERCAST,), attributes=(Attribute.FORMATION, Attribute.VARIETY, Attribute.BEAUTY))

    # --- [SCENES]

    CAMERA_PATH = "camera-path", Shot(elevation=None, form=None, seconds=10.0, rate=24.0)
    ESTABLISHING = (
        "establishing",
        Shot(elevation=None, form=None, places=2, attributes=(Attribute.COLOR, Attribute.RELIEF, Attribute.LIGHT_WITHIN, Attribute.FORMATION, Attribute.VARIETY, Attribute.HISTORY, Attribute.BEAUTY)),
    )
    SUBJECT = "subject", Shot(elevation=None, form=None, places=3, attributes=tuple(attribute for attribute in Attribute if attribute is not Attribute.MOTION))
    CLOSE = (
        "close",
        Shot(
            across=0.1,
            elevation=None,
            form=None,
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

    def conditions(self, *, opaque: bool = False) -> "tuple[Conditions, ...]":
        """The conditions it is taken in, one for each of its lights, maps and settings, without light behind the flat panel of an opaque thing."""
        shot = self.shot
        return (
            *(Conditions(view=self, light=light) for light in shot.lights if not (opaque and light is Light.TRANSMITTED and shot.form is Form.PANEL)),
            *(Conditions(view=self, channel=channel) for channel in shot.channels),
            *(Conditions(view=self, setting=setting) for setting in shot.settings),
        ) or (Conditions(view=self),)


class Conditions(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """What decides which pictures may stand beside each other, None for what nobody states.

    `specimen` names the piece a picture shows, which all crops of one photograph share. `index` counts the pictures
    of a clip, `time` its seconds and `slowdown` how many times slower than life it plays. `width` is the meters its
    columns span, as `scale` knows them, `distance` those from the camera to its middle and `thickness` those light
    crosses in it. `elevation` is the camera's height above the surface in degrees, and `rig` states lamps that stand
    apart from those of its `light`. `white` is the linear Rec.709 a white surface reads that lies in the plane of the
    thing with its face to the lamps, which holds both exposure and color balance. A renderer states it, and a card in
    a photograph settles it. `estimated` names what is stated here and only guessed, which settles nothing.
    """

    specimen: str = ""
    view: View | None = None
    light: Light | None = None
    rig: Rig | None = None
    channel: Channel | None = None
    setting: Annotated[str, msgspec.Meta(max_length=64, pattern=r"^[\w.-]*$")] = ""
    index: int | None = None
    time: NonNegative | None = None
    rate: Positive | None = None
    slowdown: Positive | None = 1.0
    form: Form | None = None
    width: Positive | None = None
    scale: Scale = Scale.STATED
    elevation: Annotated[float, msgspec.Meta(ge=-90, le=90)] | None = None
    distance: Positive | None = None
    thickness: Positive | None = None
    white: tuple[Positive, Positive, Positive] | None = None
    origin: tuple[Finite, Finite] | None = None
    estimated: frozenset[Literal["exposure", "light", "lamps", "elevation", "distance", "thickness", "cadence", "speed"]] = frozenset()

    @property
    def names(self) -> tuple[str, ...]:
        """What a person calls it by: its view, then its light, map and setting as far as it states them."""
        return tuple(filter(None, (self.view, self.light, self.channel, self.setting)))

    @property
    def amounts(self) -> tuple[str, ...]:
        """What is measured of it, each number with its unit."""
        slowdown = None if self.slowdown == 1.0 else self.slowdown
        numbers = (self.width, self.elevation, self.thickness, self.time, self.rate, slowdown, self.index)
        units = ("m across", "° elevation", "m thick", "s", "fps", "times slower than life", "frame")
        return tuple(f"{number:g} {unit}" for number, unit in zip(numbers, units, strict=True) if number is not None)

    @property
    def shot(self) -> Shot:
        """The shot of its view, or one that can show anything where it names none and shows no map."""
        view = self.view or (None if self.channel is None else View.MAPS)
        return _UNNAMED if view is None else view.shot


# --- [COMPOSITION] ----------------------------------------------------------------------

_UNNAMED: Final = Shot(elevation=None, form=None)
