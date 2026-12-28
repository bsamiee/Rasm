"""Other ways to lay a picture over its frame: mirrored, repeated, wrapped into a circle, or placed in a panorama."""

from enum import auto
from math import pi
from typing import Annotated, Final, override

import bpy
from expression import Ok
import msgspec

from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.installation import CompositorEffect, precise
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.compositing.operations.coordinates import Border, extended, shorter
from rasm.compositing.operations.optics import camera_info, projected, to_camera_space
from rasm.compositing.operations.shapes import turned
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.nodes.expressions import array_api
from rasm.nodes.expressions.conditions import menu_switch
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, math, vector_math, vector_rotate
from rasm.nodes.interfaces.sockets import Fixed
from rasm.rasters.camera.panoramas import Equirectangular, folded, from_polar, Panoramas, to_polar
from rasm.records.faults import Outcome

# --- [TYPES] ----------------------------------------------------------------------------


class Kaleidoscope(CompositorRecord, frozen=True, kw_only=True):
    """Mirrors one wedge of the picture around a point."""

    zoom: Annotated[Input[float], msgspec.Meta(ge=2.0**-15, le=2.0**15, description="Magnification about the center", extra={"usual": (0.5, 4.0)})] = 1.0
    center: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Point the mirrors meet at, in frame fractions")] = (0.5, 0.5)
    angle: Annotated[Input[float], msgspec.Meta(ge=-pi, le=pi, description="Turn of the first mirror from horizontal", extra={"unit": "rad"})] = pi / 2.0
    extension: Annotated[Input[Border], msgspec.Meta(description="What lies past the edges of the picture")] = Border.MIRROR
    mirrors: Annotated[int, Fixed, msgspec.Meta(ge=1, description="Mirror lines through the center")] = 3

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Samples the picture where each point falls once folded into the first wedge."""
        frame = inputs.space
        center = vector_math("MULTIPLY", self.center, frame.extent)
        local = turned(frame, self.center, self.angle)
        wedge = combine_xyz(*folded(local["X"], local["Y"], mirrors=self.mirrors, angle=0.0, zoom=1.0, ns=array_api))
        source = vector_math("SCALE", vector_rotate(wedge, self.angle), math("DIVIDE", 1.0, self.zoom)) + center
        return Ok(extended(inputs.color, frame.sampled(source / frame.extent), self.extension, clipped=True))

    requested = staticmethod(precise)


class Tile(CompositorRecord, frozen=True, kw_only=True):
    """Repeats the whole picture across the frame."""

    count: Annotated[Input[float], msgspec.Meta(ge=1.0, description="Copies across each side", extra={"usual": (1.0, 8.0)})] = 3.0
    center: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Point the copies shrink toward, in frame fractions")] = (0.5, 0.5)
    extension: Annotated[Input[Border], msgspec.Meta(description="Whether neighboring copies repeat or mirror each other")] = Border.MIRROR

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Samples the picture at positions scaled about the center."""
        uv = vector_math("ADD", vector_math("SCALE", vector_math("SUBTRACT", inputs.space.fraction, self.center), self.count), self.center)
        return Ok(extended(inputs.color, inputs.space.sampled(uv), self.extension, clipped=True))

    requested = staticmethod(precise)


class PolarConversion(DescribedEnum):
    """Direction of the conversion."""

    RECTANGULAR_TO_POLAR = auto(), "Wrap the picture into a circle, its bottom edge at the center"
    POLAR_TO_RECTANGULAR = auto(), "Unwrap a circle into a straight picture"


class PolarCoordinates(CompositorRecord, frozen=True, kw_only=True):
    """Wraps the picture into the largest circle its frame holds, or unwraps it."""

    conversion: Input[PolarConversion] = PolarConversion.RECTANGULAR_TO_POLAR
    extension: Annotated[Input[Border], msgspec.Meta(description="What lies past the edges of the picture")] = Border.BLACK

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Samples the picture through the conversion between angle and distance and across and up."""
        frame = inputs.space
        short, unit = shorter(frame.extent), vector_math("ADD", frame.fraction, (0.0, 0.0, 1.0))["Z"]
        offset = frame.point - frame.extent * 0.5
        s, t, _ = to_polar((offset["X"] / short + 0.5, offset["Y"] / short + 0.5, unit), array_api)
        u, v, _ = from_polar((frame.fraction["X"], frame.fraction["Y"], unit), array_api)
        unwrapped = vector_math("MULTIPLY_ADD", combine_xyz(u - 0.5, v - 0.5) / frame.extent, combine_xyz(short, short), (0.5, 0.5, 0.0))
        uv = menu_switch(self.conversion, {PolarConversion.RECTANGULAR_TO_POLAR: frame.sampled(combine_xyz(s, t)), PolarConversion.POLAR_TO_RECTANGULAR: frame.sampled(unwrapped)})
        return Ok(extended(inputs.color, uv, self.extension, clipped=True))

    requested = staticmethod(precise)


class Panorama(CompositorRecord, frozen=True, kw_only=True):
    """Places a picture from a perspective camera where it belongs in a panorama."""

    extension: Annotated[Input[Border], msgspec.Meta(description="What lies outside the camera's view")] = Border.MIRROR
    projection: Annotated[Panoramas, Fixed, msgspec.Meta(description="Projection of the panorama")] = Equirectangular()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Samples the picture along the ray of each panorama pixel, leveled to the horizon for upright projections."""
        frame, unit = inputs.space, vector_math("ADD", inputs.space.fraction, (0.0, 0.0, 1.0))["Z"]
        offset = frame.point - frame.extent * 0.5
        across, along = (offset["X"], offset["Y"]) if self.projection.centered else (frame.fraction["X"], frame.fraction["Y"])
        x, y, z, coverage = self.projection.to_ray((across, along, unit), array_api)
        ray, up = combine_xyz(x, y, z), to_camera_space((0.0, 0.0, 1.0))
        turn = combine_xyz(-math("ARCTAN2", -up["Z"], vector_math("LENGTH", combine_xyz(up["X"], up["Y"]))), 0.0, -math("ARCTAN2", up["X"], up["Y"]))
        level = Expr.of(bpy.types.FunctionNodeEulerToRotation, turn, socket_type=bpy.types.NodeSocketRotation)
        leveled = Expr.of(bpy.types.FunctionNodeRotateVector, ray, level, socket_type=bpy.types.NodeSocketVector) if self.projection.upright else ray
        return Ok(extended(inputs.color, projected(leveled, camera_info("Projection Matrix"), coverage), self.extension, clipped=True))

    requested = staticmethod(precise)


# --- [COMPOSITION] ----------------------------------------------------------------------

kaleidoscope: Final = CompositorEffect(Kaleidoscope, category="Transform", mix=Mix.RESULT, synonyms=("mirror", "symmetry", "mandala", "fold", "reflection"))
tile: Final = CompositorEffect(Tile, category="Transform", mix=Mix.RESULT, synonyms=("tiling", "repeat", "motion tile", "mirror tile", "grid"))
polar_coordinates: Final = CompositorEffect(PolarCoordinates, category="Transform", mix=Mix.RESULT, synonyms=("polar", "little planet", "tiny planet", "circle", "unwrap"))
panorama: Final = CompositorEffect(Panorama, category="Transform", mix=Mix.RESULT, synonyms=("equirectangular", "360", "fisheye", "projection", "cubemap", "vr"))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Conversion", "Kaleidoscope", "Panorama", "PolarConversion", "PolarCoordinates", "Tile", "kaleidoscope", "panorama", "polar_coordinates", "tile"]
