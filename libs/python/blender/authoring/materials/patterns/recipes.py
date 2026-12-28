"""Materials as the processes they went through, each a starting point to change."""

from collections.abc import Mapping
from types import MappingProxyType
from typing import Final

from rasm.materials.patterns.aggregates import Fractures, Matrix, Spots
from rasm.materials.patterns.ceramics import Creases, Firing, Flame, Forming, Glaze, GlazeSpeckle, Lot, Marks
from rasm.materials.patterns.layouts import Bond, Breaks, EdgeSection, Joint, Mortar, Pointing, Tolerance, Units
from rasm.materials.patterns.processes import Process
from rasm.materials.weathering.deposits import Dust, Growth, Leaks, Preference
from rasm.materials.weathering.erosion import Erosion
from rasm.materials.weathering.liquids import Salt, Water

# --- [VALUES] ---------------------------------------------------------------------------

_HANDMADE: Final[tuple[Process, ...]] = (
    Units(bond=Bond.FLEMISH, bed_joint=0.011, head_joint=0.011, tolerance=Tolerance(shift=0.002, tilt=0.012, thickness=0.0014, wander=0.0014)),
    Matrix(),
    Spots(size=0.0036, share=0.07, relief=0.18),
    Forming(),
    Firing(),
)
RECIPES: Final[Mapping[str, tuple[Process, ...]]] = MappingProxyType({
    "handmade_brick": (*_HANDMADE, Breaks(), Pointing()),
    "weathered_brick": (
        *_HANDMADE,
        Breaks(share=0.3, size=0.03),
        Pointing(missing=0.07, joint=Joint(recess=0.006)),
        Erosion(age=90.0),
        Growth(fresh=(0.74, 0.72, 0.66, 1.0), aged=(0.60, 0.58, 0.53, 1.0), thickness=0.00012, spacing=0.3, preference=Preference(edge=1.4, pit=0.4)),
        Leaks(share=0.12),
        Dust(color=(0.05, 0.045, 0.04, 1.0), amount=0.000012),
        Water(salt=Salt(loading=0.01)),
    ),
    "clinker": (
        Units(length=0.24, height=0.052, bed_joint=0.009, head_joint=0.009, bond=Bond.ENGLISH, edge=EdgeSection(width=0.0016, depth=0.0011)),
        Matrix(porosity=0.06, hardness=0.7),
        Forming(marks=Marks(share=0.3, depth=0.00012), creases=Creases(share=0.0), sand=0.0, pits=0.01),
        Firing(temperature=1395.0, spread=40.0, lots=(Lot(weight=0.7), Lot(weight=0.3, heat=70.0)), flame=Flame(share=0.35, heat=60.0)),
        Pointing(mortar=Mortar(color=(0.15, 0.145, 0.135, 1.0)), joint=Joint(recess=0.007), smear=0.02),
    ),
    "crackle_tile": (
        Units(
            length=0.1,
            height=0.1,
            bed_joint=0.003,
            head_joint=0.003,
            depth=0.006,
            bond=Bond.STACK,
            tolerance=Tolerance(shift=0.0005, tilt=0.006, thickness=0.0005, wander=0.0003),
            edge=EdgeSection(width=0.004, depth=0.0015),
        ),
        Matrix(color=(0.66, 0.60, 0.50, 1.0), porosity=0.2, relief=0.0002),
        Glaze(),
        Fractures(along=0.018, across=0.011, aperture=0.00006, depth=0.0003, bend=0.0012, reach=0.008, soaking=0.00025, divisions=4),
        GlazeSpeckle(share=0.006),
        Pointing(mortar=Mortar(color=(0.62, 0.59, 0.53, 1.0), sand=0.0005, relief=0.0002), joint=Joint(recess=0.0008, hollow=0.0004), smear=0.0),
    ),
})

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RECIPES"]
