"""Measured and reference-matched lighting presets."""

import math
from types import MappingProxyType
from typing import Final

from rasm.lighting.rigs.emitters import LightRole, Point, Spot, Sun
from rasm.lighting.rigs.layouts import Matched
from rasm.lighting.rigs.placement import Fixture, Rig

# --- [VALUES] ---------------------------------------------------------------------------

RIGS: Final = MappingProxyType({
    "Three-Point": Rig.measured(
        Fixture(role=LightRole.KEY, offset=(1.6, -1.6, 0.30), watts=250.0, side=0.6, temperature=5500.0),
        Fixture(role=LightRole.FILL, offset=(-1.6, -1.2, -0.10), watts=90.0, side=1.5, temperature=6500.0),
        Fixture(role=LightRole.RIM, offset=(0.5, 1.6, 0.80), watts=400.0, side=0.4, temperature=5000.0),
    ),
    "Hard Low Key": Rig.measured(
        Fixture(role=LightRole.KEY, offset=(2.0, -1.0, 0.40), watts=450.0, side=0.4, temperature=4500.0),
        Fixture(role=LightRole.FILL, offset=(-1.5, -1.0, -0.20), watts=25.0, side=1.0, temperature=7000.0),
        Fixture(role=LightRole.RIM, offset=(-0.4, 1.5, 0.80), watts=200.0, side=0.3, temperature=4200.0),
    ),
    "Side Key": Rig.measured(Fixture(role=LightRole.KEY, offset=(2.4, -0.6, 1.00), watts=550.0, side=0.3, temperature=4200.0)),
    "Soft High Key": Rig.measured(
        Fixture(role=LightRole.KEY, offset=(1.2, -2.0, 0.50), watts=300.0, side=2.0, temperature=5500.0),
        Fixture(role=LightRole.FILL, offset=(-1.2, -2.0, 0.50), watts=250.0, side=2.0, temperature=5500.0),
        Fixture(role=LightRole.SKY, offset=(0.0, 0.0, 2.20), watts=180.0, side=1.5, temperature=5500.0),
    ),
    "Rim Only": Rig.measured(Fixture(role=LightRole.RIM, offset=(0.0, 1.5, 1.20), watts=600.0, side=0.5, temperature=5000.0)),
    "Glamour": Rig.measured(
        Fixture(role=LightRole.KEY, offset=(0.0, -1.6, 1.40), watts=350.0, side=0.7, temperature=5500.0),
        Fixture(role=LightRole.FILL, offset=(0.0, -1.0, -0.40), watts=80.0, side=1.5, temperature=6000.0),
    ),
    "Auto": Rig(),
    "Portrait": Rig(distance=2.4, layout=Matched(softness=1.1, tint=(1.0, 0.97, 0.92))),
    "Rembrandt": Rig(color_strength=0.9, distance=2.4, layout=Matched(key=Spot(), softness=0.9, rim=math.log2(0.8), fill=math.log2(0.12), tint=(1.0, 0.95, 0.85))),
    "Butterfly": Rig(color_strength=0.8, distance=2.3, layout=Matched(softness=1.3, rim=math.log2(0.6), fill=math.log2(0.45), tint=(1.0, 0.97, 0.95))),
    "Loop": Rig(distance=2.4, layout=Matched(softness=1.1, rim=math.log2(0.7), fill=math.log2(0.3), tint=(1.0, 0.96, 0.9))),
    "Split": Rig(color_strength=0.9, distance=2.4, layout=Matched(softness=0.8, rim=math.log2(0.5), fill=math.log2(0.08), tint=(1.0, 0.98, 0.95))),
    "Clamshell": Rig(color_strength=0.7, distance=2.2, layout=Matched(softness=2.2, rim=None, fill=math.log2(0.85), tint=(1.0, 0.97, 0.96))),
    "Beauty": Rig(color_strength=0.75, distance=2.2, layout=Matched(softness=2.4, rim=math.log2(0.5), fill=math.log2(0.8), tint=(1.0, 0.96, 0.95))),
    "Cinematic": Rig(color_strength=1.0, distance=2.6, layout=Matched(key=Spot(), softness=0.7, rim=math.log2(1.5), fill=math.log2(0.15), tint=(1.05, 0.95, 0.85))),
    "Dramatic": Rig(color_strength=0.9, layout=Matched(key=Spot(), softness=0.45, rim=math.log2(0.8), fill=math.log2(0.05), tint=(1.0, 0.98, 0.92))),
    "Film Noir": Rig(color_strength=0.95, layout=Matched(key=Spot(), softness=0.4, rim=math.log2(1.2), fill=math.log2(0.03), tint=(0.98, 0.99, 1.0))),
    "Low Key": Rig(color_strength=0.9, layout=Matched(key=Spot(), softness=0.6, rim=math.log2(0.6), fill=math.log2(0.05), tint=(1.0, 0.97, 0.92))),
    "High Key": Rig(color_strength=0.55, distance=2.8, layout=Matched(softness=2.6, rim=None, fill=math.log2(0.9))),
    "Studio": Rig(color_strength=0.6, distance=2.8, layout=Matched(softness=2.2, rim=None, fill=math.log2(0.7))),
    "Product": Rig(color_strength=0.6, distance=2.7, layout=Matched(softness=2.0, rim=None, fill=math.log2(0.6))),
    "Soft Even": Rig(color_strength=0.5, distance=3.0, layout=Matched(softness=3.0, rim=None, fill=math.log2(0.95))),
    "Rim / Hair": Rig(layout=Matched(rim=math.log2(2.0), fill=math.log2(0.3), tint=(1.0, 0.98, 0.95))),
    "Backlight": Rig(color_strength=0.9, distance=2.7, layout=Matched(softness=1.2, rim=None, fill=math.log2(0.25), tint=(1.0, 0.97, 0.9))),
    "Outdoor": Rig(distance=3.0, layout=Matched(key=Sun(), rim=None, fill=math.log2(0.4), tint=(1.0, 0.97, 0.9))),
    "Sunset": Rig(color_strength=1.0, distance=3.0, layout=Matched(key=Sun(), rim=None, fill=math.log2(0.35), tint=(1.1, 0.82, 0.55))),
    "Twilight": Rig(color_strength=0.9, distance=2.9, layout=Matched(softness=1.6, rim=None, fill=math.log2(0.6), tint=(0.7, 0.8, 1.05))),
    "Neon": Rig(color_strength=1.0, layout=Matched(rim=math.log2(1.4), fill=math.log2(0.4))),
    "Candlelight": Rig(color_strength=1.0, distance=2.4, layout=Matched(key=Point(), softness=1.4, rim=None, fill=math.log2(0.5), tint=(1.12, 0.72, 0.42))),
    "Moonlight": Rig(color_strength=0.95, distance=3.0, layout=Matched(key=Sun(), softness=1.2, rim=None, fill=math.log2(0.3), tint=(0.6, 0.72, 1.05))),
    "Underlight": Rig(color_strength=0.9, distance=2.4, layout=Matched(key=Spot(), softness=0.9, rim=None, fill=math.log2(0.15), tint=(1.0, 0.95, 0.9))),
})

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RIGS"]
