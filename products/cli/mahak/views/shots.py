"""The views of every medium, each with its scale, camera, lights, settings, count and cadence, and the attributes it grades first."""

from enum import auto, StrEnum
from itertools import product
from typing import Final, Self

import msgspec

from rasm.mahak.rubric.attributes import Attribute
from rasm.mahak.views.lights import Light, Rig

# --- [VALUES] ---------------------------------------------------------------------------

STILL: Final = 3840
CROP: Final = 960

# --- [TYPES] ----------------------------------------------------------------------------


class Form(StrEnum):
    """What stands in front of the camera: a flat panel, or the form the substance has in life with a broken edge."""

    PANEL = auto()
    BODY = auto()


class Channel(StrEnum):
    """One map the maps view shows, without light."""

    COLOR = auto()
    ROUGHNESS = auto()
    HEIGHT = auto()


class Shot(msgspec.Struct, frozen=True, kw_only=True):
    """What one view shows of a thing and what a complete study holds of it.

    `across` is the meters it spans, `whole` how often it spans the thing's own size in their place, and neither
    leaves the scale to whoever frames it. `elevation` is the camera's height above the plane in degrees, None for
    a camera of its own. A study holds one picture for each of `lights`, `channels` or `settings`, at `places`
    places. A view with a `rate` is a clip of at least that many frames a second and `seconds` long, that closes in
    to `closes` meters across or turns its lamps by `turn` degrees. `mirrored` stands the first lamp where the plane
    mirrors it into the camera. `pixels` are the columns and rows drawn where nothing stands opposite, and `least`
    those of the source below which it supports no grade.
    """

    attributes: tuple[Attribute, ...]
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
    least: tuple[int, int] = (CROP, CROP)

    def conditions(self, thickness: float | None, /) -> tuple[Light | Channel | str | None, ...]:
        """What the view is shown in, a flat panel with light behind it only where its thickness is stated."""
        lit = tuple(light for light in self.lights if light is not Light.TRANSMITTED or self.form is not Form.PANEL or thickness is not None)
        return lit or self.channels or self.settings or (None,)

    def lighting(self, light: Light, time: float = 0.0, /) -> Rig:
        """The rig of a light where this view stands or turns its lamps at a moment."""
        rig = light.rig.mirrored(self.elevation) if self.mirrored and self.elevation is not None else light.rig
        return rig.turned(self.turn * time / self.seconds) if self.turn else rig

    def approach(self, time: float, /) -> float:
        """Share of its first width a view that closes in still spans at a moment, by equal steps of scale."""
        match self:
            case Shot(across=float(across), closes=float(closes), rate=float(rate)):
                return (closes / across) ** min(time / (self.seconds - 1.0 / rate), 1.0)
            case _:
                return 1.0


class View(StrEnum):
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
    LENS = "lens", Shot(across=0.01, lights=(Light.OVERCAST, Light.RAKING, Light.TRANSMITTED), attributes=(Attribute.RELIEF, Attribute.LIGHT_WITHIN, Attribute.FORMATION, Attribute.DETAIL))
    PORE = "pore", Shot(across=0.001, lights=(Light.OVERCAST, Light.RAKING), attributes=(Attribute.DETAIL,), pixels=(STILL // 2, STILL // 2))
    GRAZING = ("grazing", Shot(across=1.0, elevation=15.0, lights=(Light.STUDIO, Light.SUN), mirrored=True, attributes=(Attribute.RELIEF, Attribute.SHINE, Attribute.LIGHT_WITHIN, Attribute.HISTORY)))
    BODY = (
        "body",
        Shot(across=0.1, elevation=35.0, form=Form.BODY, lights=(Light.STUDIO, Light.SUN, Light.TRANSMITTED), attributes=(Attribute.RELIEF, Attribute.SHINE, Attribute.LIGHT_WITHIN, Attribute.BEAUTY)),
    )
    SWEEP = "sweep", Shot(across=0.1, lights=(Light.RAKING,), seconds=6.0, rate=60.0, turn=360.0, pixels=(CROP, CROP), attributes=(Attribute.SHINE, Attribute.MOTION, Attribute.HISTORY))
    WALK = "walk", Shot(across=4.0, lights=(Light.SUN,), seconds=6.0, rate=60.0, closes=0.1, pixels=(CROP, CROP), attributes=(Attribute.MOTION,))
    KIN = "kin", Shot(across=1.0, lights=(Light.OVERCAST,), places=4, pixels=(CROP, CROP), attributes=(Attribute.VARIETY,))
    MAPS = "maps", Shot(across=1.0, channels=tuple(Channel), pixels=(CROP, CROP), attributes=(Attribute.COLOR, Attribute.RELIEF, Attribute.SHINE, Attribute.FORMATION))

    # --- [SHEETS]

    SHEET = ("sheet", Shot(whole=1, lights=(Light.OVERCAST,), attributes=(Attribute.COLOR, Attribute.LIGHT_WITHIN, Attribute.FORMATION, Attribute.VARIETY, Attribute.HISTORY, Attribute.BEAUTY)))
    TILTED = "tilted", Shot(across=0.1, elevation=35.0, lights=(Light.STUDIO,), mirrored=True, attributes=(Attribute.RELIEF, Attribute.SHINE, Attribute.MOTION))
    REPEAT = "repeat", Shot(whole=3, lights=(Light.OVERCAST,), attributes=(Attribute.FORMATION, Attribute.VARIETY, Attribute.BEAUTY))

    # --- [SCENES]

    CAMERA_PATH = "camera-path", Shot(elevation=None, form=None, seconds=10.0, rate=24.0, attributes=tuple(Attribute))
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

    TAKE = (
        "take",
        Shot(elevation=None, form=None, settings=("skin", "gray-ramp", "point-light", "moving-edge"), seconds=8.0, rate=24.0, pixels=(STILL, 2160), least=(STILL, 2160), attributes=tuple(Attribute)),
    )
    RUN = "run", Shot(elevation=None, form=None, settings=("black", "gray", "white", "plate"), rate=60.0, pixels=(STILL, 2160), least=(STILL, 2160), attributes=tuple(Attribute))
    STATES = (
        "states",
        Shot(
            elevation=None,
            form=None,
            settings=tuple(f"{appearance}-{ground}-{scale}x" for appearance, ground, scale in product(("light", "dark"), ("plain", "busy"), (1, 2, 3))),
            rate=60.0,
            least=(1, 1),
            attributes=tuple(Attribute),
        ),
    )

    shot: Shot

    def __new__(cls, name: str, shot: Shot) -> Self:
        """Builds a view that holds its shot."""
        member = str.__new__(cls, name)
        member._value_, member.shot = name, shot
        return member
