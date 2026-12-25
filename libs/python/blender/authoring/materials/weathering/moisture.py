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
    darkening: Factor = 1.0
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
    """Darkens a surface as liquid replaces the air in its pores and weakens their scattering, by Kubelka and Munk, on its base and the body beneath."""
    kind = bpy.types.ShaderNodeBsdfOpenPBR
    grain = positive(value_or(surface.substrate_ior, stock_default(kind, "Specular IOR")))
    filled, stain = product(unit_factor(pores.porosity), unit_factor(pores.moisture)), transmittance(pores.solute, pores.extinction)

    def contrast(medium: Scalar, /) -> Expr:
        squared = (grain / medium) ** 2.0
        return ((squared - 1.0) / (squared + 2.0)) ** 2.0

    air = contrast(1.0)
    scattering = mixed(filled * (air > 0.0), 1.0, contrast(pores.ior) / air)

    def darkened(color: Term, /) -> Expr:
        held = vector("MINIMUM", vector("MAXIMUM", color, 0.001), 1.0)
        absorption = (1.0 - held) * (1.0 - held) / (2.0 * held)
        return scattering / (absorption + scattering + (absorption * (absorption + 2.0 * scattering)) ** 0.5) * stain

    rough = value_or(surface.diffuse_roughness, stock_default(kind, "Base Diffuse Roughness"))
    return msgspec.structs.replace(
        surface,
        base_color=darkened(value_or(surface.base_color, stock_default(kind, "Base Color"))),
        diffuse_roughness=product(rough, math("SUBTRACT", 1.0, filled)),
        parameters={role: darkened(term) if role in {"Base Color", "Subsurface Color"} else term for role, term in surface.parameters.items()},
        lengths={role: math("DIVIDE", length, scattering) if role == "Subsurface Radius" else length for role, length in surface.lengths.items()},
    )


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
    partial = 2.0 * film < span
    coverage = mixed(partial, 1.0, math("SQRT", 2.0 * film / span)) * (film > 0.0)
    depth, bare = film / coverage, 1.0 - coverage

    crossed = 2.0 * depth
    silt = crossed * positive(water.sediment)
    tint = transmittance(crossed * positive(water.solute) / film, water.solute_extinction) * transmittance(silt, water.sediment_extinction)
    clouded = coverage * (1.0 - math("EXPONENT", -silt * positive(water.sediment_scattering)))

    along = shading_vector(water.direction, vector_type="VECTOR", to="WORLD")
    speed = positive(water.speed)
    stretch = speed / (speed + water.hastening) * water.stretch * (vector("LENGTH", along) > 0.0)

    kind, under = bpy.types.ShaderNodeBsdfOpenPBR, surface.coat or Coat()
    white, coated = (1.0, 1.0, 1.0, 1.0), unit_factor(value_or(under.weight, stock_default(kind, "Coat Weight")))
    weight = mix_terms(coverage, coated, 1.0)
    laid = coverage / weight

    def over(held: Term, role: str, wet: Term, /) -> Term:
        return mix_terms(laid, value_or(held, stock_default(kind, role)), wet)

    residual = value_or(surface.residual_m, 0.0)
    relief = math("ADD", value_or(surface.height_m, 0.0), residual)
    beneath = relief if under.height_m is None else mix_terms(unit_factor(value_or(under.height_weight, coated)), relief, under.height_m)
    level = math("SUBTRACT", beneath, residual) + mixed(partial, film, span * (coverage - 0.5))
    unresolved = math("ADD", value_or(surface.slope_variance, 0.0), math("POWER", value_or(surface.roughness, stock_default(kind, "Specular Roughness")), 4.0))
    coat = msgspec.structs.replace(
        under,
        weight=weight,
        roughness=math("POWER", mix_terms(laid, *(math("POWER", rough, 4.0) for rough in (value_or(under.roughness, stock_default(kind, "Coat Roughness")), water.roughness))), 0.25),
        ior=over(under.ior, "Coat IOR", water.ior),
        color=over(under.color, "Coat Color", tint * mix_terms(coated, white, value_or(under.color, white))),
        darkening=over(under.darkening, "Coat Darkening", water.darkening),
        orientation=under.orientation or Orientation.from_tangent(along, stretch),
        slope_variance=mix_terms(laid, value_or(under.slope_variance, 0.0), bare**2.0 * unresolved),
        height_m=mixed(coverage, beneath, level),
        height_weight=1.0,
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
