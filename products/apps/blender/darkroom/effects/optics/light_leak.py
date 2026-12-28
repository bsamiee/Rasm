"""Light that found its way onto the film past a loose camera back or a worn seal."""

from typing import Annotated, Final, override

import bpy
from expression import Ok
import msgspec

from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.installation import CompositorEffect, precise
from rasm.compositing.effects.records import CompositorRecord
from rasm.compositing.operations.motion import Clock
from rasm.compositing.operations.procedural import Perlin
from rasm.nodes.expressions.textures import MapRange, Noise
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, math, mix, vector_math
from rasm.rasters.arithmetic import smoothstep
from rasm.rasters.color.processors import Stops
from rasm.rasters.sampling.noise import Seed, stream
from rasm.records.faults import Outcome
from rasm.records.fields import NonNegative, Unit

from ..operations.textures import TextureBasis

# --- [TYPES] ----------------------------------------------------------------------------


class LightLeak(CompositorRecord, frozen=True, kw_only=True):
    """Warm light spilling in from one side of the frame.

    The light enters through the back of the film, where it reaches the red layer first, so a leak
    is red at its edge and turns orange, yellow and white as it grows stronger.
    """

    intensity: Annotated[Input[Stops], msgspec.Meta(description="Brightness at the edge of the frame in stops over white", extra={"usual": (-2.0, 4.0)})] = 1.5
    angle: Annotated[Input[float], msgspec.Meta(description="Side the light comes from, counterclockwise from the right", extra={"unit": "rad"})] = 0.0
    reach: Annotated[Input[NonNegative], msgspec.Meta(description="How far the light spills in, over greater frame side", extra={"usual": (0.05, 0.8)})] = 0.35
    color: Annotated[Input[tuple[float, float, float, float]], bpy.types.NodeSocketColor, msgspec.Meta(description="Scene-linear exposure of each layer")] = (1.0, 0.22, 0.03, 1.0)
    unevenness: Annotated[Input[Unit], msgspec.Meta(description="Share of the light the texture holds back")] = 0.8
    texture: TextureBasis = TextureBasis(perlin=Perlin(texture=Noise(noise_dimensions="4D", scale=1.5, detail=1.0), cut=MapRange(from_min=0.3, from_max=0.7, interpolation_type="SMOOTHSTEP")))
    drift: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Movement of the texture per clock unit, over greater frame side")] = (0.0, 0.1)
    evolution: Annotated[Input[float], msgspec.Meta(description="Change of the texture per clock unit")] = 0.3
    seed: Input[Seed] = 0
    clock: Clock = Clock()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Adds light falling from the farthest edge along the angle, broken up by the texture."""
        frame, time = inputs.space, self.clock.time()
        toward = combine_xyz(math("COSINE", self.angle), math("SINE", self.angle))
        edge = vector_math("DOT_PRODUCT", abs(toward), frame.extent) * 0.5
        inward = edge - vector_math("DOT_PRODUCT", frame.point - frame.extent * 0.5, toward)
        falling = smoothstep(math("SUBTRACT", 1.0, inward / self.reach, clamp=True))
        point = frame.point - vector_math("SCALE", self.drift, time)
        density, _ = self.texture.sampled(point, time * self.evolution, self.seed, stream=stream(LightLeak))
        light = falling * falling * (1.0 - (1.0 - density) * self.unevenness) * math("POWER", 2.0, self.intensity)
        return Ok(mix(1.0, inputs.color, vector_math("SCALE", self.color, light), blend="ADD"))

    requested = staticmethod(precise)


# --- [COMPOSITION] ----------------------------------------------------------------------

light_leak: Final = CompositorEffect(LightLeak, synonyms=("light leaks", "leak", "film leak", "flare", "vintage", "lomo", "holga", "burn"))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LightLeak", "light_leak"]
