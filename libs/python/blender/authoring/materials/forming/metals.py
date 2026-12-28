"""Metal: its reflection from measured optical constants, and the way its sheet or casting lies."""

from enum import Enum
from typing import Annotated, override

import bpy
import msgspec

from rasm.materials.forming.fields import ruggedness
from rasm.materials.forming.processes import Length, number, picked, Process, Share, Substance, SurfaceState
from rasm.materials.surfaces.inputs import Color
from rasm.nodes.expressions.values import clamp, combine_color, combine_xyz, Expr, Input, math, mix, vector_math

# --- [TYPES] ----------------------------------------------------------------------------


class Indices(msgspec.Struct, frozen=True, kw_only=True):
    """Complex refractive index of a metal in red, green and blue light, at 650, 550 and 450 nm."""

    refractive_index: Annotated[Input, bpy.types.NodeSocketVector, msgspec.Meta(description="Index of refraction n")] = (0.238, 1.007, 1.24)
    extinction: Annotated[Input, bpy.types.NodeSocketVector, msgspec.Meta(description="Extinction coefficient k")] = (3.626, 2.582, 2.393)


class Alloy(Enum):
    """Measured metals, `CUSTOM` taking the indices stated beside it.

    Copper and gold use Johnson and Christy (1972), iron uses their 1974
    transition-metal measurements, and tin bronze samples Callet's
    polished copper with 10% tin in Virtual Restoration of Bronze, Fig. 6,
    with extinction given by the product of their plotted values.
    Ferritic stainless steel uses Karlsson and Ribbing's Avesta 393 M (1982).
    """

    COPPER = Indices()
    TIN_BRONZE = Indices(refractive_index=(0.34, 0.70, 0.94), extinction=(3.25, 2.10, 1.70))
    STAINLESS_STEEL = Indices(refractive_index=(2.194, 1.904, 1.494), extinction=(3.481, 3.170, 2.771))
    IRON = Indices(refractive_index=(2.911, 2.950, 2.585), extinction=(3.089, 2.932, 2.767))
    GOLD = Indices(refractive_index=(0.156, 0.424, 1.383), extinction=(3.602, 2.472, 1.915))
    CUSTOM = None


class Metal(Process, frozen=True, kw_only=True):
    """Makes the body of metal, rolled flat or cast uneven, for tools to work and air to change."""

    alloy: Annotated[Alloy | Expr, msgspec.Meta(description="Metal it is made of")] = Alloy.COPPER
    indices: Annotated[Indices, msgspec.Meta(description="Optical constants of a metal of your own, read where Alloy is Custom")] = Indices()
    measured: Annotated[Share, msgspec.Meta(description="1 reflects as the measured metal does, 0 takes Color and Edge Tint")] = 1.0
    color: Color = (0.82, 0.55, 0.32, 1.0)
    edge_tint: Annotated[Color, msgspec.Meta(description="Tint of what it reflects at a grazing angle")] = (0.95, 0.91, 0.87, 1.0)
    roughness: Annotated[Share, msgspec.Meta(description="Roughness inside the finest mark", extra={"usual": (0.03, 0.6)})] = 0.24
    mottle: Annotated[Share, msgspec.Meta(description="Change of that roughness from place to place", extra={"usual": (0.0, 0.4)})] = 0.1
    patch: Annotated[Length, msgspec.Meta(description="Size of those places", extra={"usual": (0.005, 0.2)})] = 0.03
    swell: Annotated[Length, msgspec.Meta(description="Standard deviation of the sheet from flat", extra={"usual": (0.0, 0.003)})] = 0.0001
    reach: Annotated[Length, msgspec.Meta(description="Distance between its swells", extra={"usual": (0.02, 1.0)})] = 0.25
    relief: Annotated[Length, msgspec.Meta(description="Standard deviation of a cast or rolled skin", extra={"usual": (0.0, 0.0003)})] = 0.000002
    grain: Annotated[Length, msgspec.Meta(description="Distance between the rises of that skin", extra={"usual": (0.0002, 0.005)})] = 0.0008
    hardness: Annotated[Share, msgspec.Meta(description="Resistance to wear, Mohs over 10")] = 0.35

    @override
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Replaces the substance by the metal, and lays its swells and its skin over the relief it finds."""
        seed, indices = held.object + self.seed, picked(Alloy, self.alloy, self.indices)
        face, edge = conductor_colors(indices.refractive_index, indices.extinction)
        gloss = clamp(math("EXPONENT", ruggedness(held.stock, self.patch, 0.55, seed=seed) * self.mottle) * self.roughness, 0.005, 1.0)
        body = Substance(color=mix(self.measured, self.color, face), roughness=gloss, ior=number(1.5), metalness=number(1.0), edge_tint=mix(self.measured, self.edge_tint, edge))
        read = math("GREATER_THAN", self.measured, 0.5)
        metal = msgspec.structs.replace(
            held.replaced(body, hardness=self.hardness), refractive_index=vector_math("SCALE", indices.refractive_index, read), extinction=vector_math("SCALE", indices.extinction, read)
        )
        swelling = ruggedness(held.stock, self.reach, 0.4, seed=seed + 1.0, octaves=3.0) * self.swell
        skin = ruggedness(held.stock, self.grain, 0.55, seed=seed + 2.0, octaves=3.0) * self.relief
        return metal.raised(swelling, self.reach, deviation=self.swell).raised(skin, self.grain, deviation=self.relief)


# --- [OPERATIONS] -----------------------------------------------------------------------


def conductor_colors(index: Input, extinction: Input, /) -> tuple[Expr, Expr]:
    """Projects complex optical constants to the facing color and edge tint of a coated OpenPBR substrate."""
    n, k = (vector_math("MAXIMUM", value, 0.0) for value in (index, extinction))
    n2, k2 = n * n, k * k
    facing = 1.0 - 4.0 * n / (n2 + 2.0 * n + 1.0 + k2)
    cosine = 1.0 / 7.0
    c2, s2 = cosine * cosine, 1.0 - cosine * cosine
    difference = n2 - k2 - s2
    norm2 = difference * difference + 4.0 * n2 * k2
    norm = combine_xyz(*(math("SQRT", norm2[channel]) for channel in ("X", "Y", "Z")))
    real2 = (norm + difference) * 0.5
    term = 2.0 * cosine * combine_xyz(*(math("SQRT", real2[channel]) for channel in ("X", "Y", "Z")))
    perpendicular = (norm + c2 - term) / (norm + c2 + term)
    parallel = (norm * c2 + s2 * s2 - term * s2) / (norm * c2 + s2 * s2 + term * s2)
    edge = perpendicular * (1.0 + parallel) * 0.5 / (facing + (1.0 - facing) * (1.0 - cosine) ** 5)
    facing_rgb, edge_rgb = (combine_color(*(math("ADD", value[channel], 0.0, clamp=True) for channel in ("X", "Y", "Z"))) for value in (facing, edge))
    return facing_rgb, edge_rgb


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Alloy", "Metal"]
