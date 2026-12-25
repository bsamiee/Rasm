"""Water in the pores and over the relief of any surface, and the salt it leaves."""

from typing import Annotated, Self

import bpy
import msgspec

from rasm.materials.surfaces.anisotropy import Orientation
from rasm.materials.surfaces.closures import stock_default
from rasm.materials.surfaces.fields import Coat, SurfaceFields
from rasm.materials.surfaces.inputs import Color, Factor, Ior, product, unit_factor, value_or
from rasm.materials.surfaces.layers import mix_terms
from rasm.materials.surfaces.normals import shading_vector
from rasm.materials.weathering.events import Exposed
from rasm.nodes.expressions.terms import Expr, math, mixed, positive, rgba, Scalar, Term, vector

# --- [TYPES] ----------------------------------------------------------------------------

type Loading = Annotated[Scalar, msgspec.Meta(ge=0.0)]
type Extinction = Annotated[Term, bpy.types.NodeSocketVector]
type Distance = Annotated[Scalar, bpy.types.NodeSocketFloatDistance]


class Pores(msgspec.Struct, frozen=True, kw_only=True):
    """Share of the surface's light that passes through its pores, and what fills them, solute in kilograms per square meter."""

    porosity: Factor = 0.35
    moisture: Factor = 0.0
    solute: Loading = 0.0
    extinction: Extinction = (100.0, 100.0, 100.0)
    ior: Ior = 1.333

    @classmethod
    def exposed(cls, exposed: Exposed, /, *, porosity: Scalar = 0.35) -> Self:
        """Takes the water and salt that transport left in the pores."""
        return cls(porosity=porosity, moisture=exposed.absorbed, solute=exposed.pore_solute)


class Water(msgspec.Struct, frozen=True, kw_only=True):
    """Mean depth of a film over relief too fine to resolve, its flow in meters per second and what it carries.

    Solute is in kilograms per square meter, sediment in kilograms per cubic meter, and extinction and
    scattering in square meters per kilogram. The highlight stretches along the flow by half its
    `stretch` at the speed of `hastening`.
    """

    film: Distance = 0.0
    relief: Distance = 0.000025
    roughness: Factor = 0.11
    ior: Ior = 1.333
    direction: Annotated[Term, bpy.types.NodeSocketVector] = (0.0, 0.0, 0.0)
    speed: Annotated[Scalar, msgspec.Meta(ge=0.0)] = 0.0
    hastening: Annotated[Scalar, msgspec.Meta(gt=0.0)] = 0.10
    stretch: Factor = 0.24
    solute: Loading = 0.0
    solute_extinction: Extinction = (0.0, 0.0, 0.0)
    sediment: Loading = 0.0
    sediment_extinction: Extinction = (130.0, 260.0, 520.0)
    sediment_scattering: Loading = 0.0
    sediment_color: Color = (0.66, 0.57, 0.40, 1.0)

    @classmethod
    def exposed(cls, exposed: Exposed, /) -> Self:
        """Takes the film that transport left on the surface."""
        return cls(film=exposed.film, direction=exposed.direction, speed=exposed.velocity, solute=exposed.dissolved)


# --- [OPERATIONS] -----------------------------------------------------------------------


def transmittance(loading: Scalar, extinction: Term, /) -> Expr:
    """Light left after a loading in kilograms per square meter, by extinction in square meters per kilogram."""
    depth = vector("SCALE", vector("MAXIMUM", extinction, 0.0), positive(loading))
    return rgba(*(math("EXPONENT", -depth[axis]) for axis in ("X", "Y", "Z")))


def soaked(surface: SurfaceFields, pores: Pores, /) -> SurfaceFields:
    """Darkens a surface as liquid replaces the air in its pores and weakens their scattering, by Kubelka and Munk."""
    kind = bpy.types.ShaderNodeBsdfOpenPBR
    dry = value_or(surface.base_color, stock_default(kind, "Base Color"))
    grain = positive(value_or(surface.substrate_ior, stock_default(kind, "Specular IOR")))
    filled = product(unit_factor(pores.porosity), unit_factor(pores.moisture))

    def contrast(medium: Scalar, /) -> Expr:
        squared = (grain / medium) ** 2.0
        return ((squared - 1.0) / (squared + 2.0)) ** 2.0

    scattering = mixed(filled, 1.0, contrast(pores.ior) / contrast(1.0))
    held = vector("MINIMUM", vector("MAXIMUM", dry, 0.001), 1.0)
    absorption = (1.0 - held) * (1.0 - held) / (2.0 * held)
    root = (absorption * (absorption + 2.0 * scattering)) ** 0.5
    wet = scattering / (absorption + scattering + root)
    rough = value_or(surface.diffuse_roughness, stock_default(kind, "Base Diffuse Roughness"))
    return msgspec.structs.replace(surface, base_color=wet * transmittance(pores.solute, pores.extinction), diffuse_roughness=product(rough, math("SUBTRACT", 1.0, filled)))


def wetted(surface: SurfaceFields, water: Water, /) -> SurfaceFields:
    """Lays a film that fills the valleys of the relief first, then stands above it.

    Relief below the texture's resolution has every height equally often between its valley and its
    crest, so a mean film `f` over a span `s` covers `sqrt(2 f / s)` of the area until its level meets
    the crests. The film keeps its volume at every level. Where it leaves the surface bare, the
    coat follows what lies beneath, and a coat already there shows through.

    Returns:
        The surface under its film, with the covered share and the depth of the water as controls.
    """
    film, span = positive(water.film), positive(water.relief)
    coverage = mixed(2.0 * film < span, 1.0, math("SQRT", 2.0 * film / span)) * (film > 0.0)
    depth = film / coverage
    level = mixed(2.0 * film < span, film, span * (coverage - 0.5))
    bare = 1.0 - coverage

    crossed = 2.0 * depth
    silt = crossed * positive(water.sediment)
    tint = transmittance(crossed * positive(water.solute) / film, water.solute_extinction) * transmittance(silt, water.sediment_extinction)
    clouded = coverage * (1.0 - math("EXPONENT", -silt * positive(water.sediment_scattering)))

    along = shading_vector(water.direction, vector_type="VECTOR", to="WORLD")
    speed = positive(water.speed)
    stretch = speed / (speed + water.hastening) * water.stretch * (vector("LENGTH", along) > 0.0)
    kind, ground = bpy.types.ShaderNodeBsdfOpenPBR, value_or(surface.height_m, 0.0)
    under = surface.coat or Coat(weight=0.0, roughness=water.roughness, ior=water.ior, color=tint)
    beneath = under.height_m if under.height_m is not None else math("ADD", ground, value_or(surface.residual_m, 0.0))
    kept = value_or(under.slope_variance, 0.0)

    def over(held: Term, role: str, laid: Term, /) -> Term:
        return mix_terms(coverage, value_or(held, stock_default(kind, role)), laid)

    coat = msgspec.structs.replace(
        under,
        weight=over(under.weight, "Coat Weight", 1.0),
        roughness=over(under.roughness, "Coat Roughness", water.roughness),
        ior=over(under.ior, "Coat IOR", water.ior),
        color=over(under.color, "Coat Color", tint),
        orientation=under.orientation or Orientation.from_tangent(along, stretch),
        slope_variance=math("ADD", kept, bare**2.0 * math("POWER", value_or(surface.roughness, 0.0), 4.0)),
        height_m=mixed(coverage, beneath, math("ADD", ground, level)),
    )
    color = value_or(surface.base_color, stock_default(kind, "Base Color"))
    return msgspec.structs.replace(surface, base_color=mixed(clouded, color, water.sediment_color), coat=coat, controls={**surface.controls, "wetness": coverage, "water_m": depth})


def crusted(ground: SurfaceFields, substance: SurfaceFields, loading: Scalar, /, *, cover: Loading = 0.004, density: Annotated[Scalar, msgspec.Meta(gt=0.0)] = 1200.0) -> tuple[Expr, SurfaceFields]:
    """Lays a substance over a ground by its loading in kilograms per square meter, half of the ground hidden at `cover`.

    Returns:
        Layer for `SurfaceFields.outputs`, whose area and thickness hold the loading at a density in kilograms per cubic meter.
    """
    held, base = positive(loading), value_or(ground.height_m, 0.0)
    thickness = math("DIVIDE", math("ADD", held, cover), density)
    laid = msgspec.structs.replace(substance, height_m=math("ADD", math("ADD", base, value_or(substance.height_m, 0.0)), thickness), geometry_m=value_or(ground.geometry_m, base))
    return held / math("ADD", held, cover), laid


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Pores", "Water", "crusted", "soaked", "transmittance", "wetted"]
