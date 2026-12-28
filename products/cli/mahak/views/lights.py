"""The lights a thing is seen in, each by its lamps, its sky and the lux it puts on the thing."""

import copy
import math
from typing import Annotated

import msgspec

from rasm.records.fields import Positive, Unit
from rasm.records.structs import FieldEnum

# --- [TYPES] ----------------------------------------------------------------------------


class Lamp(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """One lamp by its angles in degrees: height above the plane, turn around it from the camera's right, and the width it spans seen from the thing.

    `edge` is its light at the rim over that in the middle, half for a softbox behind one cloth.
    """

    elevation: Annotated[float, msgspec.Meta(ge=-90.0, le=90.0)]
    azimuth: float = 0.0
    width: Positive
    share: Unit = 1.0
    edge: Positive = 1.0
    kelvin: Positive

    @property
    def direction(self) -> tuple[float, float, float]:
        """Unit vector from the thing toward the lamp, x to the camera's right, y away from it and z off the plane."""
        height, turn = math.radians(self.elevation), math.radians(self.azimuth)
        return math.cos(height) * math.cos(turn), math.cos(height) * math.sin(turn), math.sin(height)


class Rig(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """One light: lux on the thing, the share a sky gives with its color temperature, lamps for the rest and a black flag in a dark room.

    `horizon` is the light of the sky at the horizon over that overhead, 1 for an even one.
    """

    illuminance: Positive
    sky: Unit = 0.0
    horizon: Positive = 1.0
    kelvin: Positive = 6500.0
    lamps: tuple[Lamp, ...] = ()
    flag: Lamp | None = None

    def mirrored(self, elevation: float, /) -> "Rig":
        """Stands the first lamp where the plane mirrors it into a camera at an elevation."""
        return copy.replace(self, lamps=(*(copy.replace(lamp, elevation=elevation, azimuth=90.0) for lamp in self.lamps[:1]), *self.lamps[1:]))

    def turned(self, angle: float, /) -> "Rig":
        """Turns every lamp around the thing."""
        return copy.replace(self, lamps=tuple(copy.replace(lamp, azimuth=(lamp.azimuth + angle) % 360.0) for lamp in self.lamps))

    def alike(self, other: "Rig", /, *, within: float = 5.0) -> bool:
        """Whether both rigs light a thing from the same sides, their lamps taken in order and no further apart than some degrees."""
        apart = (math.acos(min(1.0, math.sumprod(own.direction, real.direction))) for own, real in zip(self.lamps, other.lamps, strict=False))
        return len(self.lamps) == len(other.lamps) and all(angle <= math.radians(within) for angle in apart)


class Light(FieldEnum):
    """The five lights a view is drawn in, each with its rig."""

    OVERCAST = "overcast", Rig(illuminance=10_000.0, sky=1.0, horizon=1.0 / 3.0)
    SUN = "sun", Rig(illuminance=100_000.0, sky=0.15, kelvin=12_000.0, lamps=(Lamp(elevation=45.0, azimuth=60.0, width=0.53, share=0.85, kelvin=5600.0),))
    STUDIO = (
        "studio",
        Rig(
            illuminance=2_000.0,
            lamps=(Lamp(elevation=50.0, azimuth=135.0, width=40.0, share=0.7, edge=0.5, kelvin=5000.0), Lamp(elevation=35.0, azimuth=20.0, width=40.0, share=0.3, edge=0.5, kelvin=5000.0)),
            flag=Lamp(elevation=30.0, azimuth=270.0, width=60.0, share=0.0, kelvin=5000.0),
        ),
    )
    RAKING = "raking", Rig(illuminance=2_000.0, lamps=(Lamp(elevation=10.0, azimuth=155.0, width=2.0, kelvin=5000.0),))
    TRANSMITTED = "transmitted", Rig(illuminance=2_000.0, lamps=(Lamp(elevation=-90.0, width=120.0, kelvin=5000.0),))

    rig: Rig
