"""Light and haze from a drifting texture: fire, smoke, mist, clouds and light leaks."""

from typing import Annotated, Final, override

import bpy
import msgspec

from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.installation import CompositorEffect, precise
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.compositing.operations.emission import Incandescence
from rasm.compositing.operations.motion import Clock
from rasm.compositing.operations.procedural import Perlin
from rasm.compositing.operations.shapes import turned
from rasm.nodes.expressions.conditions import switch
from rasm.nodes.expressions.textures import MapRange, Noise
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, math, set_alpha, vector_math
from rasm.nodes.interfaces.sockets import PanelToggle
from rasm.rasters.sampling.noise import Seed, stream
from rasm.records.faults import Outcome
from rasm.records.fields import NonNegative

from ..operations.emission import Emission, OptionalEmission, SpectrumKind
from ..operations.textures import TextureBasis

# --- [TYPES] ----------------------------------------------------------------------------


class Smoke(msgspec.Struct, frozen=True, kw_only=True):
    """Light the texture takes away and scatters, as smoke does."""

    use: PanelToggle = False
    density: Annotated[Input[NonNegative], msgspec.Meta(description="Thickness where the texture is densest, 1 letting about a third of the light through", extra={"usual": (0.0, 5.0)})] = 2.0
    color: Annotated[Input[tuple[float, float, float, float]], bpy.types.NodeSocketColor, msgspec.Meta(description="Scene-linear light the smoke scatters")] = (0.04, 0.04, 0.04, 1.0)


class EllipticFalloff(msgspec.Struct, frozen=True, kw_only=True):
    """Ellipse the texture thins out toward."""

    use: PanelToggle = True
    size: Annotated[Input[tuple[NonNegative, NonNegative]], msgspec.Meta(description="Half width and half height over greater frame side")] = (0.5, 0.5)


class Vortex(msgspec.Struct, frozen=True, kw_only=True):
    """Texture wound around the center, as in a whirl or a tunnel."""

    use: PanelToggle = False
    radius: Annotated[Input[NonNegative], msgspec.Meta(description="Reach of the winding over greater frame side")] = 0.25
    twirl: Annotated[Input[float], msgspec.Meta(description="Turn at the center, none at the radius", extra={"unit": "rad"})] = 3.0
    arms: Annotated[Input[int], msgspec.Meta(ge=0, description="Repeats of the texture around the center, none leaving rings")] = 1
    spin: Annotated[Input[float], msgspec.Meta(description="Turn per clock unit", extra={"unit": "rad"})] = 1.0
    tunnel: Annotated[Input[NonNegative], msgspec.Meta(description="Travel into the texture toward the rim, over the radius")] = 1.0

    def wound(self, axis: Expr, time: Expr) -> Expr:
        """Places the point on a cone, whose circumference the texture repeats around."""
        reach = vector_math("LENGTH", axis) / self.radius
        phase = math("MULTIPLY_ADD", math("ARCTAN2", axis["Y"], axis["X"]), self.arms, math("MULTIPLY_ADD", 1.0 - reach, self.twirl, time * self.spin))
        return vector_math("SCALE", combine_xyz(math("COSINE", phase), math("SINE", phase), self.tunnel), math("MINIMUM", reach, 1.0) * self.radius)


class FractalNoise(CompositorRecord, frozen=True, kw_only=True):
    """Fire, smoke, mist, clouds or light leaks from a texture that drifts and evolves."""

    glow: Annotated[OptionalEmission, msgspec.Meta(description="Light the texture gives off, as a flame does")] = OptionalEmission(
        use=True, kind=SpectrumKind.INCANDESCENCE, incandescence=Incandescence(cool=800.0), intensity=0.0
    )
    smoke: Smoke = Smoke()
    texture: TextureBasis = TextureBasis(perlin=Perlin(texture=Noise(noise_dimensions="4D", scale=2.5, detail=4.0, distortion=1.0), stretch=2.0, cut=MapRange(from_min=0.17)))
    drift: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Movement per clock unit, over greater frame side")] = (0.0, 2.8)
    evolution: Annotated[Input[float], msgspec.Meta(description="Change of the shapes per clock unit")] = 0.0
    center: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Point the texture is placed about, in frame fractions")] = (0.5, 0.0)
    angle: Annotated[Input[float], msgspec.Meta(description="Turn of the texture and its drift", extra={"unit": "rad"})] = 0.0
    falloff: EllipticFalloff = EllipticFalloff()
    vortex: Vortex = Vortex()
    seed: Input[Seed] = 0
    clock: Clock = Clock()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Gives off light and takes it away by the density of the texture, with the smoke's coverage as alpha."""
        time = self.clock.time()
        axis = turned(inputs.space, self.center, self.angle)
        reach = math("MAXIMUM", 1.0 - vector_math("LENGTH", vector_math("DIVIDE", axis, self.falloff.size)), 0.0)
        point = switch(self.vortex.use, axis, self.vortex.wound(axis, time)) - vector_math("SCALE", self.drift, time)
        lost = switch(self.falloff.use, 0.0, 1.0 - reach * reach)
        density, tone = self.texture.sampled(point, time * self.evolution, self.seed, stream=stream(FractalNoise.texture), loss=lost)
        coverage = 1.0 - switch(self.smoke.use, 1.0, math("EXPONENT", -(density * self.smoke.density)))

        def lit(color: Expr) -> Expr:
            light = switch(self.glow.use, (0.0, 0.0, 0.0), vector_math("SCALE", color, density))
            return set_alpha(light + vector_math("SCALE", self.smoke.color, coverage), coverage)

        return self.glow.emitter(inputs.config).map(lambda emit: lit(emit(tone)))

    requested = staticmethod(precise)


# --- [COMPOSITION] ----------------------------------------------------------------------

fractal_noise: Final = CompositorEffect(
    FractalNoise,
    mix=Mix.RESULT,
    main=(FractalNoise.glow, Emission.intensity),
    synonyms=("noise", "fire", "flame", "smoke", "mist", "clouds", "light leak", "plasma", "flow", "vortex", "tunnel", "procedural", "turbulent noise"),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FractalNoise", "fractal_noise"]
