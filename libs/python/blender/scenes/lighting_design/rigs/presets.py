"""Rigs by name: measured setups, portrait patterns and looks matched to a picture."""

from collections.abc import Mapping
import math
from types import MappingProxyType
from typing import Final

from rasm.lighting_design.rigs.emitters import Angle, Area, Card, Light, LightRole, Point, Spot, Sun
from rasm.lighting_design.rigs.layouts import Matched
from rasm.lighting_design.rigs.placement import Fixture, Rig

# --- [OPERATIONS] -----------------------------------------------------------------------


def _pattern(key: Light, /, *, fill: Angle, ratio: float, rim: float | None = None) -> Rig:
    """Returns a key with a broad fill at an angle and an opposite rim, `ratio` and `rim` the shares of the key's light each gives."""
    rims = (
        ()
        if rim is None
        else (Light(role=LightRole.RIM, azimuth=key.turned(math.pi).azimuth, elevation=math.radians(40.0), size=math.radians(20.0), stops=math.log2(rim), temperature=key.temperature),)
    )
    broad = Light(role=LightRole.FILL, azimuth=fill.azimuth, elevation=fill.elevation, size=math.radians(60.0), stops=math.log2(ratio), temperature=key.temperature)
    return Rig(distance=2.4, lights=(key, broad, *rims))


# --- [VALUES] ---------------------------------------------------------------------------

RIGS: Final[Mapping[str, Rig | Matched]] = MappingProxyType({
    "Three-Point": Rig.measured(
        Fixture(role=LightRole.KEY, offset=(1.6, -1.6, 0.30), power=250.0, width=0.6, temperature=5500.0),
        Fixture(role=LightRole.FILL, offset=(-1.6, -1.2, -0.10), power=90.0, width=1.5, temperature=6500.0),
        Fixture(role=LightRole.RIM, offset=(0.5, 1.6, 0.80), power=400.0, width=0.4, temperature=5000.0),
    ),
    "Hard Low Key": Rig.measured(
        Fixture(role=LightRole.KEY, offset=(2.0, -1.0, 0.40), power=450.0, width=0.4, temperature=4500.0),
        Fixture(role=LightRole.FILL, offset=(-1.5, -1.0, -0.20), power=25.0, width=1.0, temperature=7000.0),
        Fixture(role=LightRole.RIM, offset=(-0.4, 1.5, 0.80), power=200.0, width=0.3, temperature=4200.0),
    ),
    "Side Key": Rig.measured(Fixture(role=LightRole.KEY, offset=(2.4, -0.6, 1.00), power=550.0, width=0.3, temperature=4200.0)),
    "Soft High Key": Rig.measured(
        Fixture(role=LightRole.KEY, offset=(1.2, -2.0, 0.50), power=300.0, width=2.0, temperature=5500.0),
        Fixture(role=LightRole.FILL, offset=(-1.2, -2.0, 0.50), power=250.0, width=2.0, temperature=5500.0),
        Fixture(role=LightRole.TOP, offset=(0.0, 0.0, 2.20), power=180.0, width=1.5, temperature=5500.0),
    ),
    "Rim Only": Rig.measured(Fixture(role=LightRole.RIM, offset=(0.0, 1.5, 1.20), power=600.0, width=0.5, temperature=5000.0)),
    "Glamour": Rig.measured(
        Fixture(role=LightRole.KEY, offset=(0.0, -1.6, 1.40), power=350.0, width=0.7, temperature=5500.0),
        Fixture(role=LightRole.FILL, offset=(0.0, -1.0, -0.40), power=80.0, width=1.5, temperature=6000.0),
    ),
    "Rembrandt": _pattern(Light(azimuth=math.radians(50.0), elevation=math.radians(45.0), size=math.radians(20.0), temperature=4800.0), fill=Angle(azimuth=math.radians(-20.0)), ratio=0.12, rim=0.8),
    "Loop": _pattern(Light(azimuth=math.radians(38.0), elevation=math.radians(20.0), size=math.radians(35.0), temperature=5200.0), fill=Angle(azimuth=math.radians(-20.0)), ratio=0.3, rim=0.7),
    "Split": _pattern(Light(azimuth=math.radians(90.0), size=math.radians(30.0), temperature=5600.0), fill=Angle(azimuth=math.radians(-20.0)), ratio=0.08),
    "Butterfly": _pattern(Light(elevation=math.radians(45.0), size=math.radians(30.0), temperature=5600.0), fill=Angle(elevation=math.radians(-20.0)), ratio=0.45, rim=0.6),
    "Clamshell": _pattern(Light(elevation=math.radians(45.0), size=math.radians(50.0), temperature=5600.0), fill=Angle(elevation=math.radians(-40.0)), ratio=0.7),
    "Backlight": _pattern(Light(azimuth=math.pi, elevation=math.radians(35.0), size=math.radians(25.0), temperature=5600.0), fill=Angle(), ratio=0.25),
    "Underlight": _pattern(Light(emitter=Spot(), elevation=math.radians(-45.0), size=math.radians(10.0), temperature=4800.0), fill=Angle(azimuth=math.radians(-20.0)), ratio=0.15),
    "Dark-Field Glass": Rig(lights=(Light(azimuth=math.pi, size=math.radians(100.0), emitter=Area(shape="RECTANGLE"), temperature=5600.0),), cards=(Card(azimuth=math.pi, size=math.radians(50.0)),)),
    "Auto": Matched(),
    "Portrait": Matched(rig=Rig(distance=2.4), softness=1.1, tint=(1.0, 0.97, 0.92)),
    "Beauty": Matched(rig=Rig(color_strength=0.75, distance=2.2), softness=2.4, rim=math.log2(0.5), fill=math.log2(0.8), tint=(1.0, 0.96, 0.95)),
    "Cinematic": Matched(rig=Rig(color_strength=1.0, distance=2.6), key=Spot(), softness=0.7, rim=math.log2(1.5), fill=math.log2(0.15), tint=(1.05, 0.95, 0.85)),
    "Dramatic": Matched(rig=Rig(color_strength=0.9), key=Spot(), softness=0.45, rim=math.log2(0.8), fill=math.log2(0.05), tint=(1.0, 0.98, 0.92)),
    "Film Noir": Matched(rig=Rig(color_strength=0.95), key=Spot(), softness=0.4, rim=math.log2(1.2), fill=math.log2(0.03), tint=(0.98, 0.99, 1.0)),
    "Low Key": Matched(rig=Rig(color_strength=0.9), key=Spot(), softness=0.6, rim=math.log2(0.6), fill=math.log2(0.05), tint=(1.0, 0.97, 0.92)),
    "High Key": Matched(rig=Rig(color_strength=0.55, distance=2.8), softness=2.6, rim=None, fill=math.log2(0.9)),
    "Studio": Matched(rig=Rig(color_strength=0.6, distance=2.8), softness=2.2, rim=None, fill=math.log2(0.7)),
    "Product": Matched(rig=Rig(color_strength=0.6, distance=2.7), softness=2.0, rim=None, fill=math.log2(0.6)),
    "Soft Even": Matched(rig=Rig(color_strength=0.5, distance=3.0), softness=3.0, rim=None, fill=math.log2(0.95)),
    "Strong Rim": Matched(rim=math.log2(2.0), fill=math.log2(0.3), tint=(1.0, 0.98, 0.95)),
    "Outdoor": Matched(rig=Rig(distance=3.0), key=Sun(), rim=None, fill=math.log2(0.4), tint=(1.0, 0.97, 0.9)),
    "Sunset": Matched(rig=Rig(color_strength=1.0, distance=3.0), key=Sun(), rim=None, fill=math.log2(0.35), tint=(1.1, 0.82, 0.55)),
    "Twilight": Matched(rig=Rig(color_strength=0.9, distance=2.9), softness=1.6, rim=None, fill=math.log2(0.6), tint=(0.7, 0.8, 1.05)),
    "Neon": Matched(rig=Rig(color_strength=1.0), rim=math.log2(1.4), fill=math.log2(0.4)),
    "Candlelight": Matched(rig=Rig(color_strength=1.0, distance=2.4), key=Point(), softness=1.4, rim=None, fill=math.log2(0.5), tint=(1.12, 0.72, 0.42)),
    "Moonlight": Matched(rig=Rig(color_strength=0.95, distance=3.0), key=Sun(), softness=1.2, rim=None, fill=math.log2(0.3), tint=(0.6, 0.72, 1.05)),
})

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RIGS"]
