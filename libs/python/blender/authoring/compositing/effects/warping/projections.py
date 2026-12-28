"""Other ways to lay a picture over its frame: mirrored, wrapped into a circle, or placed in a panorama."""

from enum import auto
from math import pi
from typing import Annotated, Final, override

import bpy
from expression import Ok
import msgspec

from rasm.compositing.effects.declaration import CompositorEffect, Mix
from rasm.compositing.effects.graphs import GraphInputs
from rasm.compositing.effects.warping.warps import Warp
from rasm.compositing.operations.coordinates import Border, shorter, WarpSampling
from rasm.compositing.operations.optics import camera_info, projected, to_camera_space
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.nodes.expressions import array_api
from rasm.nodes.expressions.conditions import menu_switch
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, math, vector_math, vector_rotate
from rasm.nodes.interfaces.sockets import Fixed
from rasm.rasters.camera.panoramas import Equirectangular, folded, from_polar, Panoramas, to_polar
from rasm.records.faults import Outcome

# --- [TYPES] ----------------------------------------------------------------------------


class Kaleidoscope(Warp, frozen=True, kw_only=True):
    """Mirrors one wedge of the picture around a point."""

    zoom: Annotated[Input[float], msgspec.Meta(ge=2.0**-15, le=2.0**15, description="Magnification about the center", extra={"usual": (0.5, 4.0)})] = 1.0
    center: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Point the mirrors meet at, in frame fractions")] = (0.5, 0.5)
    rotation: Annotated[Input[float], msgspec.Meta(ge=-pi, le=pi, description="Turn of the first mirror from horizontal", extra={"unit": "rad"})] = pi / 2.0
    sampling: WarpSampling = WarpSampling(extension_x=Border.MIRROR, extension_y=Border.MIRROR)
    mirrors: Annotated[int, Fixed, msgspec.Meta(ge=1, description="Mirror lines through the center")] = 3

    @override
    def read_from(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Folds each point into the first wedge."""
        frame = inputs.space
        center, local = vector_math("MULTIPLY", self.center, frame.extent), frame.about(self.center, self.rotation)
        wedge = combine_xyz(*folded(local["X"], local["Y"], mirrors=self.mirrors, angle=0.0, zoom=1.0, ns=array_api))
        source = vector_math("SCALE", vector_rotate(wedge, self.rotation), math("DIVIDE", 1.0, self.zoom)) + center
        return Ok(vector_math("ADD", source / frame.extent, (0.0, 0.0, 1.0)))


class PolarConversion(DescribedEnum):
    """Direction of the conversion."""

    RECTANGULAR_TO_POLAR = auto(), "Wrap the picture into a circle, its bottom edge at the center"
    POLAR_TO_RECTANGULAR = auto(), "Unwrap a circle into a straight picture"


class PolarCoordinates(Warp, frozen=True, kw_only=True):
    """Wraps the picture into the largest circle its frame holds, or unwraps it."""

    conversion: Input[PolarConversion] = PolarConversion.RECTANGULAR_TO_POLAR
    sampling: WarpSampling = WarpSampling(extension_x=Border.BLACK, extension_y=Border.BLACK)

    @override
    def read_from(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Converts between angle and distance and across and up."""
        frame = inputs.space
        short, unit = shorter(frame.extent), vector_math("ADD", frame.fraction, (0.0, 0.0, 1.0))["Z"]
        offset = frame.about()
        s, t, _ = to_polar((offset["X"] / short + 0.5, offset["Y"] / short + 0.5, unit), array_api)
        u, v, _ = from_polar((frame.fraction["X"], frame.fraction["Y"], unit), array_api)
        unwrapped = vector_math("MULTIPLY_ADD", combine_xyz(u - 0.5, v - 0.5) / frame.extent, combine_xyz(short, short), (0.5, 0.5, 0.0))
        place = menu_switch(self.conversion, {PolarConversion.RECTANGULAR_TO_POLAR: combine_xyz(s, t), PolarConversion.POLAR_TO_RECTANGULAR: unwrapped})
        return Ok(vector_math("ADD", place, (0.0, 0.0, 1.0)))


class Panorama(Warp, frozen=True, kw_only=True):
    """Places a picture from a perspective camera where it belongs in a panorama."""

    sampling: WarpSampling = WarpSampling(extension_x=Border.MIRROR, extension_y=Border.MIRROR)
    projection: Annotated[Panoramas, Fixed, msgspec.Meta(description="Projection of the panorama")] = Equirectangular()

    @override
    def read_from(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Follows the ray of each panorama pixel, leveled to the horizon for upright projections."""
        frame, unit = inputs.space, vector_math("ADD", inputs.space.fraction, (0.0, 0.0, 1.0))["Z"]
        offset = frame.about()
        across, along = (offset["X"], offset["Y"]) if self.projection.centered else (frame.fraction["X"], frame.fraction["Y"])
        x, y, z, coverage = self.projection.to_ray((across, along, unit), array_api)
        ray, up = combine_xyz(x, y, z), to_camera_space((0.0, 0.0, 1.0))
        turn = combine_xyz(-math("ARCTAN2", -up["Z"], vector_math("LENGTH", combine_xyz(up["X"], up["Y"]))), 0.0, -math("ARCTAN2", up["X"], up["Y"]))
        level = Expr.of(bpy.types.FunctionNodeEulerToRotation, turn, socket_type=bpy.types.NodeSocketRotation)
        leveled = Expr.of(bpy.types.FunctionNodeRotateVector, ray, level, socket_type=bpy.types.NodeSocketVector) if self.projection.upright else ray
        met = projected(leveled, camera_info("Projection Matrix"), coverage)
        place = frame.from_uv(met)
        return Ok(combine_xyz(place["X"], place["Y"], met["Z"]))


# --- [COMPOSITION] ----------------------------------------------------------------------

kaleidoscope: Final = CompositorEffect(Kaleidoscope, category="Transform", mix=Mix.RESULT, synonyms=("mirror", "symmetry", "mandala", "fold", "reflection"))
polar_coordinates: Final = CompositorEffect(PolarCoordinates, category="Transform", mix=Mix.RESULT, synonyms=("polar", "little planet", "tiny planet", "circle", "unwrap"))
panorama: Final = CompositorEffect(Panorama, category="Transform", mix=Mix.RESULT, synonyms=("equirectangular", "360", "fisheye", "projection", "cubemap", "vr"))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Kaleidoscope", "Panorama", "PolarConversion", "PolarCoordinates", "kaleidoscope", "panorama", "polar_coordinates"]
