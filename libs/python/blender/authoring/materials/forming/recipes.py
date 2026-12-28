"""Processes under the names an artist looks for, and materials as the processes they went through, each a starting point to change."""

from collections.abc import Mapping
from math import pi
from types import MappingProxyType
from typing import Final

from msgspec.structs import replace

from rasm.materials.forming.aggregates import Aggregate, Fractures, Matrix, Patches, Spots
from rasm.materials.forming.ceramics import Creases, Firing, Flame, Forming, Glaze, Lot
from rasm.materials.forming.concrete import Formwork, Lifts, Ties, WoodGrain
from rasm.materials.forming.fields import Coverage, Fronts, Population, Relief, Strokes, Variation
from rasm.materials.forming.finishes import Abrasion, Blows, Machined, Scratches
from rasm.materials.forming.layouts import Bond, Breaks, EdgeSection, Joint, Mortar, Pointing, Tolerance, Units
from rasm.materials.forming.metals import Alloy, Corroding, Corrosion, Metal, Tarnish
from rasm.materials.forming.processes import Coating, Crust, Process, Solid, Stock
from rasm.materials.forming.shading import blend_surfaces, surface_properties, surroundings
from rasm.materials.forming.stone import Attitude, Banded, Beds, Crystals, Mineral, Shells, Veined
from rasm.materials.weathering.deposits import Dust, Erosion, Growth, Leaks, Preference
from rasm.materials.weathering.storms import Water
from rasm.nodes.groups.definitions import GroupFunction
from rasm.nodes.interfaces.controls import item_key

# --- [OPERATIONS] -----------------------------------------------------------------------


def paste(clouds: Coverage, /) -> tuple[Process, ...]:
    """Cement paste clouded in two shades, under the pale fines that bled from it."""
    body = Matrix(
        color=(0.40, 0.385, 0.36, 1.0),
        solid=Solid(roughness=0.86, ior=1.52, hardness=0.45, pores=0.16),
        relief=Relief(height=0.00002, wavelength=0.0006),
        mottle=Variation(amount=0.04, wavelength=0.0006, raggedness=0.5),
        clouds=clouds,
    )
    fines = Coating(color=(0.56, 0.545, 0.51, 1.0), roughness=0.95, hiding=0.00015)
    return body, Patches(film=fines, thickness=0.00012, place=Coverage(share=0.2, raggedness=0.6, stretch=1.8, border=0.9), age=100.0)


def speckle(share: float, /) -> Spots:
    """Iron that bled from the body into a glaze and ran with it."""
    color = (0.10, 0.045, 0.02, 1.0)
    return Spots(pale=color, dark=color, roughness=0.1, opacity=0.7, bodies=Population(size=0.0012, share=share, raggedness=0.3), relief=0.0, stretch=1.6, grading=0.5)


def _named(*kinds: type[Process]) -> Mapping[str, tuple[Process, ...]]:
    return {item_key(kind): (kind(),) for kind in kinds}


# --- [VALUES] ---------------------------------------------------------------------------

_CLOUDS: Final = Coverage(share=0.33, size=0.7, stretch=1.8, border=2.0)
_SAWN: Final = Machined(angle=pi / 2.0, feed=0.004, ridge=0.00015, fullness=1.0, unevenness=0.7, runout=0.0, shake=0.12, faded=0.3)
_GRANITE: Final = Crystals(
    size=0.005,
    spread=1.0,
    raggedness=0.3,
    shade=0.0,
    glint=0.0,
    border=0.0,
    step=0.0,
    figure=0.08,
    minerals=(
        Mineral(weight=0.09, color=(0.014, 0.013, 0.013, 1.0), shade=0.3, roughness=0.2, hardness=0.28, scattering=0.0),
        Mineral(weight=0.33, color=(0.55, 0.535, 0.54, 1.0), hardness=0.62),
        Mineral(weight=0.23, color=(0.56, 0.49, 0.42, 1.0)),
        Mineral(weight=0.35, color=(0.24, 0.23, 0.225, 1.0), shade=0.22, roughness=0.06, hardness=0.7, scattering=0.3),
    ),
)
PROCESSES: Final[Mapping[str, Mapping[str, tuple[Process | GroupFunction[...], ...]]]] = MappingProxyType({
    "bodies": _named(Stock, Matrix, Aggregate, Spots, Patches, Fractures),
    "layouts": _named(Units, Breaks, Pointing),
    "ceramics": {**_named(Forming, Firing, Glaze), "glaze_speckle": (speckle(0.02),)},
    "concrete": {"paste": paste(_CLOUDS), **_named(Lifts, WoodGrain, Formwork, Ties)},
    "stone": {**_named(Banded, Veined, Crystals, Shells), "granite": (_GRANITE,)},
    "metals": _named(Metal, Tarnish, Corrosion),
    "finishes": {"saw_marks": (_SAWN,), **_named(Machined, Blows, Scratches, Abrasion)},
    "weathering": _named(Growth, Leaks, Dust, Erosion, Water),
    "surfaces": {function.body.__name__: (function,) for function in (blend_surfaces, surface_properties, surroundings)},
})
"""Starting points of single processes, and the nodes that read or join surfaces, by the trade they belong to."""

_HANDMADE: Final[tuple[Process, ...]] = (
    Units(bond=Bond.FLEMISH, bed_joint=0.011, head_joint=0.011, tolerance=Tolerance(shift=0.001, drift=0.001, end_rise=0.00085, lippage=0.001, thickness=0.0014, bow=0.0007)),
    Matrix(),
    Spots(bodies=Population(size=0.0036, share=0.07, halvings=3), relief=0.18),
    Forming(),
    Firing(),
)
_EVEN: Final = Relief(height=0.0002, wavelength=0.06)
_FORM: Final = Units(
    length=2.4,
    height=1.2,
    bed_joint=0.0012,
    head_joint=0.0012,
    depth=0.0,
    cut=(0.0, 0.0, 0.0),
    bond=Bond.STACK,
    tolerance=Tolerance(shift=0.0, drift=0.0, end_rise=0.0, lippage=0.0002, thickness=0.0003, bow=0.0),
    edge=EdgeSection(width=0.0, depth=0.0, corner=0.0),
)
RECIPES: Final[Mapping[str, tuple[Process, ...]]] = MappingProxyType({
    "handmade_brick": (*_HANDMADE, Breaks(), Pointing()),
    "weathered_brick": (
        *_HANDMADE,
        Breaks(chips=Population(size=0.03, share=0.3, raggedness=0.35)),
        Pointing(missing=Coverage(share=0.07, size=0.06, raggedness=0.6, border=0.2), joint=Joint(recess=0.006)),
        Erosion(age=90.0),
        Growth(
            film=Crust(color=(0.74, 0.72, 0.66, 1.0), aged=(0.60, 0.58, 0.53, 1.0), roughness=0.92, turning=15.0),
            thickness=0.00012,
            fronts=Fronts(spacing=0.3),
            preference=Preference(edge=1.4, pit=0.4),
        ),
        Leaks(share=0.12),
        Dust(film=Coating(color=(0.05, 0.045, 0.04, 1.0), roughness=0.95, hiding=0.00002), amount=0.000012),
        Water(salt=replace(Water().salt, loading=0.01)),
    ),
    "clinker": (
        Units(length=0.24, height=0.052, bed_joint=0.009, head_joint=0.009, bond=Bond.ENGLISH, edge=EdgeSection(width=0.0016, depth=0.0011)),
        Matrix(solid=Solid(roughness=0.88, hardness=0.7, pores=0.06)),
        Forming(marks=Strokes(share=0.3, depth=0.00012), creases=Creases(place=Coverage(share=0.0)), sand=Population(share=0.0, halvings=1), pits=Population(size=0.0035, share=0.01, raggedness=0.3)),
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
            tolerance=Tolerance(shift=0.0005, lippage=0.0003, thickness=0.0005, bow=0.00015),
            edge=EdgeSection(width=0.004, depth=0.0015),
        ),
        Matrix(color=(0.66, 0.60, 0.50, 1.0), solid=Solid(roughness=0.88, hardness=0.45, pores=0.2)),
        Glaze(),
        Fractures(along=0.018, across=0.011, aperture=0.00006, depth=0.0003, bend=Relief(height=0.0012, wavelength=0.008, raggedness=0.5), soaking=0.00025, divisions=4),
        speckle(0.006),
        Pointing(
            mortar=Mortar(color=(0.62, 0.59, 0.53, 1.0), sand=Population(size=0.0005, share=0.24), relief=Relief(height=0.0002, wavelength=0.02, raggedness=0.6)),
            joint=Joint(recess=0.0008, hollow=0.0004),
            smear=0.0,
        ),
    ),
    "board_formed_concrete": (
        *paste(_CLOUDS),
        Lifts(),
        replace(
            _FORM, length=3.6, height=0.2, bed_joint=0.0025, head_joint=0.0025, bond=Bond.RUNNING, tolerance=Tolerance(shift=0.0, drift=0.0, end_rise=0.0, lippage=0.0006, thickness=0.0011, bow=0.0)
        ),
        WoodGrain(),
        replace(_SAWN, feed=0.0045, ridge=-0.00012),
        Formwork(),
        Spots(opacity=0.0, bodies=Population(size=0.008, share=0.006, gathering=1.4, cluster=0.25, halvings=3), relief=-0.9),
    ),
    "panel_formed_concrete": (
        *paste(replace(_CLOUDS, share=0.45, size=0.35, stretch=1.3)),
        Lifts(line=0.0002),
        _FORM,
        Formwork(fin=0.0006, batch=0.02, leak=-0.08, leakage=0.008),
        Ties(),
        Spots(opacity=0.0, bodies=Population(size=0.009, share=0.008, gathering=1.2, cluster=0.3, halvings=3), relief=-0.9),
        Leaks(share=0.15, thickness=0.000012),
    ),
    "washed_aggregate": (*paste(_CLOUDS), Aggregate()),
    "bush_hammered_concrete": (*paste(_CLOUDS), Aggregate(cut=0.003, recess=0.0), Blows(bruising=0.35)),
    "limestone": (
        Units(length=0.6, height=0.3, bed_joint=0.004, head_joint=0.004, depth=0.008, edge=EdgeSection(width=0.001, depth=0.0006, corner=0.001)),
        Banded(),
        Shells(),
        Spots(opacity=0.0, bodies=Population(size=0.0025, share=0.03, gathering=1.0, cluster=0.05, halvings=3), relief=-0.7),
        replace(_SAWN, ridge=0.00006, faded=0.6),
        Pointing(joint=Joint(recess=0.001), smear=0.02),
    ),
    "sandstone": (
        Units(length=0.45, height=0.22, bed_joint=0.008, head_joint=0.008),
        Banded(
            pale=(0.58, 0.40, 0.24, 1.0),
            dark=(0.36, 0.19, 0.10, 1.0),
            solid=Solid(roughness=0.72, ior=1.55, hardness=0.35, pores=0.2),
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
    "granite": (Units(length=0.8, height=0.4, bed_joint=0.004, head_joint=0.004, depth=0.008), _GRANITE),
    "brushed_steel": (Metal(alloy=Alloy.STAINLESS_STEEL, roughness=0.18), Scratches(strokes=Strokes(share=1.0, length=0.12, width=0.00014, depth=0.0000035, stray=0.0005))),
    "rusted_steel": (Metal(alloy=Alloy.IRON, roughness=0.3), Corrosion(), Leaks(film=Coating(color=(0.24, 0.085, 0.02, 1.0), roughness=0.8, hiding=0.00002), thickness=0.00001)),
    "hammered_copper": (
        Metal(),
        Blows(size=0.014, slope=0.12, softness=0.3),
        Tarnish(),
        Corrosion(metal=Corroding.COPPER, age=25.0, pits=Population(share=0.0), preference=Preference(edge=0.2, pit=1.6)),
    ),
    "galvanized_steel": (Metal(alloy=Alloy.CUSTOM, measured=0.0, color=(0.56, 0.58, 0.60, 1.0), roughness=0.3), Crystals(size=0.012, shade=0.12, glint=0.35, border=0.05)),
})

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PROCESSES", "RECIPES"]
