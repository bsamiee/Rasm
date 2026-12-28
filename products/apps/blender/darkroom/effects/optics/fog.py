"""Fog, haze and mist from the depth of a rendered scene, absorbing its light and scattering its own."""

from enum import auto
from math import log
from typing import Annotated, Final, override

import bpy
from expression import Ok, Some
import msgspec

from rasm.compositing.color.transforms import with_alpha
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.installation import CompositorEffect, depth_precise
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.compositing.operations.filters import blurred
from rasm.compositing.operations.optics import camera_object, to_camera_space
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.nodes.expressions.choices import switched, where
from rasm.nodes.expressions.terms import Expr, Input, math, mixed, vector
from rasm.rasters.color.colorimetry import srgb_eotf
from rasm.rasters.color.processors import GRAY
from rasm.rasters.sampling.noise import Seed, stream
from rasm.records.faults import Outcome
from rasm.records.fields import NonNegative, Unit
from rasm.render.cameras.settings import camera_type

from ..operations.filters import antialiased
from ..operations.motion import Clock
from ..operations.nodes import menu_switch, PanelToggle
from ..operations.optics import view_ray
from ..operations.textures import TextureBasis

# --- [VALUES] ---------------------------------------------------------------------------

HAZE_LEVEL: Final = float(srgb_eotf(217 / 255))

# --- [TYPES] ----------------------------------------------------------------------------


class Distance(DescribedEnum):
    """What the thickness of the fog is measured along."""

    RAY = auto(), "The line of sight, so the fog is even across the frame"
    DEPTH = auto(), "The camera's axis, so a wall facing the camera fogs evenly"


class Source(DescribedEnum):
    """Light the fog scatters toward the camera."""

    AMBIENT = auto(), "One color, as under an overcast sky"
    DIFFUSED = auto(), "The picture itself, spread through the fog and tinted"


class Ambient(msgspec.Struct, frozen=True, kw_only=True):
    """Fog lit evenly in one color."""

    color: Annotated[Input[tuple[float, float, float, float]], bpy.types.NodeSocketColor, msgspec.Meta(description="Scene-linear color of the fog")] = (HAZE_LEVEL, HAZE_LEVEL, HAZE_LEVEL, 1.0)


class Diffused(msgspec.Struct, frozen=True, kw_only=True):
    """Fog glowing with the light of the scene behind it."""

    tint: Annotated[Input[tuple[float, float, float, float]], bpy.types.NodeSocketColor, msgspec.Meta(description="Scene-linear color multiplying the spread light")] = (GRAY, GRAY, GRAY, 1.0)
    radius: Annotated[Input[NonNegative], msgspec.Meta(description="Blur radius of the spread light over greater frame side")] = 0.75


class Height(msgspec.Struct, frozen=True, kw_only=True):
    """Fog lying low and thinning upward, for valleys and ground mist."""

    use: PanelToggle = False
    level: Annotated[Input[float], msgspec.Meta(description="World height where the fog has its stated visibility", extra={"unit": "m"})] = 0.0
    falloff: Annotated[Input[float], msgspec.Meta(ge=1e-3, description="Rise over which the fog thins to about a third", extra={"unit": "m"})] = 10.0


class Patches(msgspec.Struct, frozen=True, kw_only=True):
    """Fog thinned unevenly by a drifting texture."""

    use: PanelToggle = False
    variation: Annotated[Input[Unit], msgspec.Meta(description="Largest share of the fog the texture removes")] = 1.0
    seed: Input[Seed] = 0
    texture: TextureBasis = TextureBasis()
    clock: Clock = Clock(speed=0.0)


class Cutoff(msgspec.Struct, frozen=True, kw_only=True):
    """Distance past which the picture keeps its light, for a sky without depth."""

    use: PanelToggle = False
    distance: Annotated[Input[NonNegative], msgspec.Meta(description="Distance where the fog ends", extra={"unit": "m"})] = 1000.0


class Fog(CompositorRecord, frozen=True, kw_only=True):
    """Fog, haze or mist thickening with distance, measured in the scene's own lengths."""

    visibility: Annotated[
        Input[float], msgspec.Meta(ge=1e-3, description="Distance at which 5 percent of a surface's light is left, as weather reports state visibility", extra={"unit": "m", "usual": (20.0, 2000.0)})
    ] = 90.0
    start: Annotated[Input[NonNegative], msgspec.Meta(description="Distance where the fog begins", extra={"unit": "m"})] = 0.0
    distance: Input[Distance] = Distance.RAY
    source: Input[Source] = Source.AMBIENT
    ambient: Ambient = Ambient()
    diffused: Diffused = Diffused()
    height: Height = Height()
    patches: Patches = Patches()
    cutoff: Cutoff = Cutoff()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Mixes the scattered light over the picture by the share the fog absorbs, coverage joining alpha.

        Returns:
            The picture under its fog. Fog that thins with height is summed along each line of sight in closed form, from where it begins to the surface.
        """
        color, frame, height, patches = inputs.color, inputs.space, self.height, self.patches
        ray, depth = view_ray(color), inputs.layer("Depth")
        along = menu_switch(self.distance, {Distance.RAY: depth / abs(ray["Z"]), Distance.DEPTH: depth})
        length = math("MAXIMUM", along - self.start, 0.0)

        climb = vector("DOT_PRODUCT", ray, to_camera_space((0.0, 0.0, 1.0)))
        entering = (camera_object("Location", bpy.types.NodeSocketVector)["Z"] - height.level + climb * self.start) / height.falloff
        rise = climb * length / height.falloff
        thinning = math("EXPONENT", math("MINIMUM", -entering, 50.0)) * where(abs(rise) > 1e-4, (1.0 - math("EXPONENT", -rise)) / rise, 1.0)

        thickness = length * switched(height.use, 1.0, thinning) * (log(20.0) / self.visibility)
        transmitted = math("EXPONENT", -thickness)
        kept = antialiased(where(math("MULTIPLY", self.cutoff.use, along > self.cutoff.distance), 1.0, transmitted))
        (density, _) = patches.texture.sampled(frame.point, patches.clock.time(), patches.seed, stream=stream(Patches.texture))
        coverage = (1.0 - kept) * (1.0 - switched(patches.use, 0.0, density * patches.variation))

        spread = blurred(color, frame.pixel_size(self.diffused.radius))
        light = menu_switch(self.source, {Source.AMBIENT: self.ambient.color, Source.DIFFUSED: vector("MULTIPLY", spread, self.diffused.tint)})
        return Ok(with_alpha(mixed(coverage, color, light), math("MULTIPLY_ADD", color["Alpha"], 1.0 - coverage, coverage)))

    requested = staticmethod(depth_precise)


# --- [COMPOSITION] ----------------------------------------------------------------------

fog: Final = CompositorEffect(
    Fog,
    mix=Mix.RESULT,
    synonyms=("atmosphere", "haze", "mist", "smog", "depth fog", "height fog", "ground fog", "aerial perspective", "scattering", "beer-lambert"),
    check=Some(lambda _addon, scene, _entry: camera_type("PERSP", "ORTHO").check(bpy.context, Some(scene))),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Ambient", "Cutoff", "Diffused", "Distance", "Fog", "Height", "Patches", "Source", "fog"]
