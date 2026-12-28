"""Materials as the processes they went through, each a starting point to change."""

from collections.abc import Mapping
from types import MappingProxyType
from typing import Final

from rasm.materials.patterns.aggregates import Aggregate, Fractures, Matrix, Spots
from rasm.materials.patterns.ceramics import Creases, Firing, Flame, Forming, Glaze, GlazeSpeckle, Lot, Marks
from rasm.materials.patterns.concrete import Formwork, Lifts, Paste, Ties, WoodGrain
from rasm.materials.patterns.finishes import Blows, SawMarks, Scratches
from rasm.materials.patterns.layouts import Bond, Breaks, EdgeSection, Joint, Mortar, Pointing, Tolerance, Units
from rasm.materials.patterns.metals import Alloy, Metal
from rasm.materials.patterns.processes import Process
from rasm.materials.patterns.stone import Attitude, Banded, Beds, Crystals, Granite, Shells, Veined
from rasm.materials.weathering.corrosion import Corroding, Corrosion, Tarnish
from rasm.materials.weathering.deposits import Dust, Growth, Leaks, Preference
from rasm.materials.weathering.erosion import Abrasion, Erosion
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
    "board_formed_concrete": (
        Paste(),
        Lifts(),
        Units(
            length=3.6,
            height=0.2,
            bed_joint=0.0025,
            head_joint=0.0025,
            depth=0.0,
            cut=(0.0, 0.0, 0.0),
            bond=Bond.RUNNING,
            tolerance=Tolerance(shift=0.0, tilt=0.002, thickness=0.0011, wander=0.0002),
            edge=EdgeSection(width=0.0, depth=0.0, corner=0.0),
        ),
        WoodGrain(),
        SawMarks(pitch=0.0045, depth=-0.00012),
        Formwork(),
        Spots(opacity=0.0, size=0.008, share=0.006, relief=-0.9, gathering=1.4, cluster=0.25),
    ),
    "panel_formed_concrete": (
        Paste(shaded=0.45, cloud=0.35, stretch=1.3),
        Lifts(line=0.0002),
        Units(
            length=2.4,
            height=1.2,
            bed_joint=0.0012,
            head_joint=0.0012,
            depth=0.0,
            cut=(0.0, 0.0, 0.0),
            bond=Bond.STACK,
            tolerance=Tolerance(shift=0.0, tilt=0.0002, thickness=0.0003, wander=0.0002),
            edge=EdgeSection(width=0.0, depth=0.0, corner=0.0),
        ),
        Formwork(fin=0.0006, batch=0.02, leak=-0.08, leakage=0.008),
        Ties(),
        Spots(opacity=0.0, size=0.009, share=0.008, relief=-0.9, gathering=1.2, cluster=0.3),
        Leaks(share=0.15, thickness=0.000012),
    ),
    "washed_aggregate": (Paste(), Aggregate()),
    "bush_hammered_concrete": (Paste(), Aggregate(cut=0.003, recess=0.0), Blows(bruising=0.35)),
    "limestone": (
        Units(length=0.6, height=0.3, bed_joint=0.004, head_joint=0.004, depth=0.008, edge=EdgeSection(width=0.001, depth=0.0006, corner=0.001)),
        Banded(),
        Shells(),
        Spots(opacity=0.0, size=0.0025, share=0.03, relief=-0.7, gathering=1.0, cluster=0.05),
        SawMarks(depth=0.00006, faded=0.6),
        Pointing(joint=Joint(recess=0.001), smear=0.02),
    ),
    "sandstone": (
        Units(length=0.45, height=0.22, bed_joint=0.008, head_joint=0.008),
        Banded(
            pale=(0.58, 0.40, 0.24, 1.0),
            dark=(0.36, 0.19, 0.10, 1.0),
            porosity=0.2,
            softening=0.35,
            recession=0.0015,
            attitude=Attitude(rise=0.05),
            beds=Beds(thickness=0.03, lamina=0.003, striping=0.45),
        ),
        Blows(size=0.009, slope=0.25),
        Pointing(),
        Erosion(age=80.0),
    ),
    "marble": (Units(length=1.2, height=0.6, bed_joint=0.0015, head_joint=0.0015, depth=0.004, bond=Bond.STACK), Veined(), Crystals(), Abrasion(polish=0.7)),
    "granite": (Units(length=0.8, height=0.4, bed_joint=0.004, head_joint=0.004, depth=0.008), Granite()),
    "brushed_steel": (Metal(alloy=Alloy.STAINLESS_STEEL, roughness=0.18), Scratches(share=1.0, length=0.12, width=0.00014, depth=0.0000035)),
    "rusted_steel": (Metal(alloy=Alloy.IRON, roughness=0.3), Corrosion(), Leaks(color=(0.24, 0.085, 0.02, 1.0), thickness=0.00001)),
    "hammered_copper": (Metal(), Blows(size=0.014, slope=0.12, softness=0.3), Tarnish(), Corrosion(metal=Corroding.COPPER, age=25.0, pits=0.0, preference=Preference(edge=0.2, pit=1.6, moisture=2.0))),
    "galvanized_steel": (Metal(alloy=Alloy.CUSTOM, measured=0.0, color=(0.56, 0.58, 0.60, 1.0), roughness=0.3), Crystals(size=0.012, shade=0.12, glint=0.35, border=0.05)),
})

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RECIPES"]
