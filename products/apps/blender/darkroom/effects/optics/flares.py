"""Light of a source in the picture: rays through gaps in front of it, and the flare it draws in a lens."""

from collections.abc import Callable
from enum import auto
from functools import partial
from math import tau
from typing import Annotated, Final, override

import bpy
from expression import Error, Ok, Option, Some
import msgspec
from rasm.nodes.expressions.conditions import menu_switch, switch
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, math, mix, vector_math, vector_rotate
from rasm.nodes.expressions.zones import repeat_zone
from rasm.nodes.interfaces.controls import decode_controls
from rasm.nodes.settings.ramps import ColorRamp, ColorStop

from rasm.addons.addon import Addon
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.inputs import captured, valued
from rasm.compositing.effects.installation import CompositorEffect, depth_precise
from rasm.compositing.effects.records import CompositorRecord
from rasm.compositing.operations.coordinates import dimensions, uv_mapped
from rasm.compositing.operations.emission import Gradient, Tint
from rasm.compositing.operations.filters import blurred, glare, highlight
from rasm.compositing.operations.motion import Clock, hashed
from rasm.compositing.operations.optics import Sighted
from rasm.compositing.operations.procedural import Perlin
from rasm.compositing.operations.shapes import coverage
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.nodes.expressions.textures import Noise
from rasm.nodes.interfaces.menus import MenuItem
from rasm.nodes.interfaces.sockets import NodeInput, PanelToggle
from rasm.rasters.sampling.noise import Seed, stream
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import NonNegative, Unit
from rasm.render.cameras.settings import camera_type
from rasm.render.view_layers.passes import PassRequest

from ..operations.emission import Emission, SpectrumKind
from ..operations.filters import Highlights, statistic
from ..operations.optics import Iris
from ..operations.textures import TextureBasis

# --- [TYPES] ----------------------------------------------------------------------------

# --- [SOURCE]


class SourceKind(DescribedEnum):
    """What the light comes from."""

    FRAME_POSITION = auto(), "A point of the frame, set by hand or keyed"
    OBJECT = auto(), "An object of the scene, followed through the scene camera"
    SUN = auto(), "A light too far away to move past, shining from where an object's Z axis points, as a sun lamp does"


class LightSource(msgspec.Struct, frozen=True, kw_only=True):
    """Where the light comes from."""

    kind: Annotated[Input[SourceKind], msgspec.Meta(description="What the light comes from")] = SourceKind.FRAME_POSITION
    position: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Place in the frame, in frame fractions")] = (0.3, 0.6)
    object: Annotated[Input[IdName | None], bpy.types.NodeSocketObject, msgspec.Meta(description="Object the light follows, or whose Z axis points to the sun")] = None
    occlusion: Annotated[Input[bool], msgspec.Meta(description="Hide the light of an object behind surfaces nearer to the camera")] = True

    def located(self, inputs: GraphInputs) -> tuple[Expr, Expr, Expr]:
        """Returns the source's frame fractions, whether it lies ahead of the camera, and the pixels with a surface in front of it."""
        kinds = menu_switch(self.kind, dict.fromkeys(SourceKind, 0.0))
        placed, distant = (kinds.at(MenuItem.of(kind).name, bpy.types.NodeSocketBool) for kind in (SourceKind.FRAME_POSITION, SourceKind.SUN))
        sighted = Sighted.of(self.object, distant)
        occluded = switch(placed, (inputs.layer("Depth", bpy.types.NodeSocketFloat) < sighted.depth) * self.occlusion, 0.0)
        return switch(placed, sighted.position, self.position), switch(placed, sighted.ahead, 1.0), occluded

    def checked(self, scene: bpy.types.Scene) -> Outcome[None]:
        """Refuses a source without its object, and a camera that cannot see it."""
        match self.kind, self.object:
            case SourceKind.FRAME_POSITION, _:
                return Ok(None)
            case _, None:
                return Error(Fault.of(Reason.ABSENT, "Source", member="object"))
            case kind, _:
                return camera_type(*(("PERSP",) if kind is SourceKind.SUN else ("PERSP", "ORTHO"))).check(bpy.context, Some(scene))


# --- [RAYS]


class LightRays(CompositorRecord, frozen=True, kw_only=True):
    """Rays fanning out from a light through the gaps between nearer surfaces, as sunlight does through trees."""

    length: Annotated[Input[NonNegative], msgspec.Meta(description="Reach of the rays over greater frame side", extra={"usual": (0.2, 0.8)})] = 0.5
    color: Annotated[Input[tuple[float, float, float, float]], bpy.types.NodeSocketColor, msgspec.Meta(description="Scene-linear color and strength of the rays")] = (1.0, 1.0, 1.0, 1.0)
    jitter: Annotated[Input[Unit], NodeInput(node=bpy.types.CompositorNodeGlare, input="Jitter")] = 0.0
    source: LightSource = LightSource()
    highlights: Highlights = Highlights()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Adds the highlights that nothing hides, smeared away from the light."""
        frame, source = inputs.space, inputs.color
        position, ahead, occluded = self.source.located(inputs)
        light = vector_math("SCALE", highlight(source, self.highlights.threshold, self.highlights.smoothness), 1.0 - occluded)
        size = frame.pixels(self.length) / vector_math("LENGTH", dimensions(source))
        rays = glare(light, "Sun Beams", inputs={"Sun Position": frame.sampled(position), "Size": size, "Jitter": self.jitter})
        return Ok(mix(1.0, source, vector_math("SCALE", vector_math("MULTIPLY", rays, self.color), ahead), blend="ADD"))

    @staticmethod
    @override
    def requested(layer: str) -> Outcome[PassRequest]:
        """Requests the depth that hides an object's light."""
        return Ok(PassRequest.depth(layer, precise=False))


# --- [FLARE]


class Hotspot(msgspec.Struct, frozen=True, kw_only=True):
    """The light itself, as a bright disc."""

    use: PanelToggle = True
    softness: Annotated[Input[NonNegative], msgspec.Meta(description="Width of the disc's soft edge over greater frame side")] = 0.01
    light: Annotated[Emission, msgspec.Meta(description="Light from the middle of the disc to its rim")] = Emission(
        kind=SpectrumKind.TINT, tint=Tint(start=(1.0, 0.9, 0.8, 1.0), end=(1.0, 0.9, 0.8, 1.0)), intensity=3.0
    )


class Starburst(msgspec.Struct, frozen=True, kw_only=True):
    """Fine streaks standing around the light."""

    use: PanelToggle = True
    length: Annotated[Input[NonNegative], msgspec.Meta(description="Reach of the streaks over greater frame side")] = 0.25
    streaks: Annotated[Input[NonNegative], msgspec.Meta(description="How many streaks fit around the light, about", extra={"usual": (6.0, 60.0)})] = 24.0
    sharpness: Annotated[Input[float], msgspec.Meta(ge=1.0, description="Narrowness of each streak", extra={"usual": (1.0, 10.0)})] = 3.0
    light: Annotated[Emission, msgspec.Meta(description="Light from the root of a streak to its tip")] = Emission(
        kind=SpectrumKind.TINT, tint=Tint(start=(1.0, 0.9, 0.8, 1.0), end=(1.0, 0.9, 0.8, 1.0)), intensity=0.0
    )
    texture: Annotated[TextureBasis, msgspec.Meta(description="Texture the streaks are drawn from")] = TextureBasis(perlin=Perlin(texture=Noise(noise_dimensions="4D", scale=1.0, roughness=0.563)))
    clock: Clock = Clock(speed=0.0)


class AnamorphicStreak(msgspec.Struct, frozen=True, kw_only=True):
    """Long line through the light, as an anamorphic lens draws it."""

    use: PanelToggle = False
    length: Annotated[Input[NonNegative], msgspec.Meta(description="Reach of each half over greater frame side")] = 0.6
    thickness: Annotated[Input[NonNegative], msgspec.Meta(description="Width of the line over greater frame side")] = 0.004
    angle: Annotated[Input[float], msgspec.Meta(description="Counterclockwise turn from horizontal", extra={"unit": "rad"})] = 0.0
    light: Annotated[Emission, msgspec.Meta(description="Light from the middle of the line to its ends")] = Emission(
        kind=SpectrumKind.TINT, tint=Tint(start=(0.04, 0.34, 1.0, 1.0), end=(0.04, 0.34, 1.0, 1.0)), intensity=0.0
    )


class Halo(msgspec.Struct, frozen=True, kw_only=True):
    """Ring of light reflected inside the lens."""

    use: PanelToggle = True
    magnification: Annotated[Input[float], msgspec.Meta(description="Place on the line from the light through the frame center, the light at 1 and the center at 0")] = -0.4
    radius: Annotated[Input[NonNegative], msgspec.Meta(description="Radius of the ring over greater frame side")] = 0.2
    width: Annotated[Input[NonNegative], msgspec.Meta(description="Width of the ring over greater frame side")] = 0.02
    softness: Annotated[Input[NonNegative], msgspec.Meta(description="Width of its soft edges over greater frame side")] = 0.02
    light: Annotated[Emission, msgspec.Meta(description="Light from the inner edge of the ring to the outer")] = Emission(
        kind=SpectrumKind.TINT, tint=Tint(start=(0.124, 0.009, 0.194, 1.0), end=(0.124, 0.009, 0.194, 1.0)), intensity=0.0
    )


class GhostColoring(DescribedEnum):
    """What decides the color of a ghost."""

    EACH = auto(), "One color for each ghost, by its place in the row"
    ALONG = auto(), "Color changing along the line of ghosts, across each one as well"


class GhostRow(msgspec.Struct, frozen=True, kw_only=True):
    """Images of the iris strung along the line from the light through the frame center."""

    use: PanelToggle = True
    count: Annotated[Input[int], msgspec.Meta(ge=1, description="Ghosts in the row", extra={"usual": (3, 15)})] = 5
    first: Annotated[Input[float], msgspec.Meta(description="Place of the first ghost, the light at 1 and the frame center at 0")] = 0.6
    last: Annotated[Input[float], msgspec.Meta(description="Place of the last ghost")] = -1.0
    radius: Annotated[Input[NonNegative], msgspec.Meta(description="Radius of the largest ghost over greater frame side")] = 0.03
    variation: Annotated[Input[Unit], msgspec.Meta(description="How much ghosts differ in size and stray from even spacing")] = 0.5
    softness: Annotated[Input[Unit], msgspec.Meta(description="Width of each ghost's soft edge over its radius")] = 0.3
    fringe: Annotated[Input[float], msgspec.Meta(ge=-1.0, le=1.0, description="Color at the rim of each ghost, toward blue above zero")] = 0.0
    coloring: Annotated[Input[GhostColoring], msgspec.Meta(description="What decides the color of a ghost")] = GhostColoring.EACH
    light: Annotated[Emission, msgspec.Meta(description="Light from the first ghost to the last")] = Emission(
        kind=SpectrumKind.GRADIENT,
        gradient=Gradient(ramp=ColorRamp(stops=(ColorStop(position=0.0, color=(0.12, 0.02, 0.2)), ColorStop(position=0.5, color=(0.02, 0.1, 0.08)), ColorStop(position=1.0, color=(0.2, 0.08, 0.02))))),
        intensity=0.0,
    )
    iris: Iris = Iris()

    def lit(self, axis: Expr, offset: Expr, seed: Input[Seed], emit: Callable[[Expr], Expr]) -> Expr:
        """Sums the light of the row.

        Args:
            axis: The light's place about the frame center.
            offset: Each pixel's place about the frame center.
            seed: Number selecting sizes and spacing.
            emit: Light of a tone.

        Returns:
            Scene-linear light, the smaller ghosts brighter as they gather the same light on less area.
        """
        point = self.iris.image(self.fringe)
        soft = blurred(point, math("MULTIPLY", self.softness, 256.0), extend_bounds=True)
        margin = vector_math("DIVIDE", dimensions(point), dimensions(soft))
        along = vector_math("DOT_PRODUCT", offset, axis) / vector_math("DOT_PRODUCT", axis, axis)
        graded = math("DIVIDE", along - self.first, math("SUBTRACT", self.last, self.first), clamp=True)

        def reflected(index: Expr, held: Expr) -> Expr:
            drawn = hashed(seed, float(stream(GhostRow)), instance=index)
            shrink = 1.0 - drawn["X"] * self.variation
            slot = math("MULTIPLY_ADD", drawn["Y"] - 0.5, self.variation, index + 0.5) / self.count
            place = mix(slot, self.first, self.last)
            flipped = vector_math("SCALE", offset - vector_math("SCALE", axis, place), math("MULTIPLY_ADD", place < 0.0, -2.0, 1.0)) / (shrink * self.radius)
            uv = vector_math("MULTIPLY_ADD", flipped, vector_math("MULTIPLY", margin, (0.5, 0.5, 0.0)), (0.5, 0.5, 1.0))
            ghost = vector_math("SCALE", uv_mapped(soft, uv, interpolation="Anisotropic"), 1.0 / (shrink * shrink))
            return held + vector_math("MULTIPLY", ghost, emit(menu_switch(self.coloring, {GhostColoring.EACH: slot, GhostColoring.ALONG: graded})))

        return repeat_zone(self.count, combine_xyz(), reflected, key=Some("ghosts"))


class LensFlare(CompositorRecord, frozen=True, kw_only=True):
    """Flare of one light in a lens, drawn from its parts: the light, streaks, an anamorphic line, a ring and ghosts."""

    size: Annotated[Input[NonNegative], msgspec.Meta(description="Radius of the light over greater frame side", extra={"usual": (0.005, 0.03)})] = 0.01
    source: LightSource = LightSource()
    hotspot: Hotspot = Hotspot()
    starburst: Starburst = Starburst()
    anamorphic_streak: AnamorphicStreak = AnamorphicStreak()
    halo: Halo = Halo()
    ghosts: GhostRow = GhostRow()
    seed: Input[Seed] = 0

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Adds every part in use, dimmed by the share of the light that nearer surfaces hide."""
        frame, burst, line, ring = inputs.space, self.starburst, self.anamorphic_streak, self.halo
        center, pixel = frame.extent * 0.5, 1.0 / frame.greater
        position, ahead, occluded = self.source.located(inputs)
        axis, offset = position * frame.extent - center, frame.point - position * frame.extent
        distance = vector_math("LENGTH", offset)

        def fading(reach: Input, length: Input[float]) -> tuple[Expr, Expr]:
            """Share of the way to the end, and the square of what is left."""
            left = math("MAXIMUM", math("SUBTRACT", length, reach), 0.0) / length
            return math("MINIMUM", math("DIVIDE", reach, length), 1.0), left * left

        edge, diameter = distance - self.size, Some(math("MULTIPLY", self.size, 2.0))
        disc = coverage(edge, diameter, 0.0, pixel)
        visible = ahead * (1.0 - statistic(disc * occluded, "Mean") / statistic(disc, "Mean"))

        around = vector_math("SCALE", vector_math("NORMALIZE", offset), math("DIVIDE", burst.streaks, tau))
        streak, _ = burst.texture.sampled(around, burst.clock.time(), self.seed, stream=stream(Starburst))
        burst_tone, burst_left = fading(distance, burst.length)
        turned = vector_rotate(offset, line.angle, inverted=True)
        line_tone, line_left = fading(abs(turned["X"]), line.length)
        across = vector_math("LENGTH", offset + vector_math("SCALE", axis, math("SUBTRACT", 1.0, ring.magnification))) - ring.radius
        drawn = (
            (self.hotspot, coverage(edge, diameter, self.hotspot.softness, pixel), fading(distance, self.size)[0]),
            (burst, math("MAXIMUM", math("MULTIPLY_ADD", streak, 2.0, -1.0), 0.0) ** burst.sharpness * burst_left, burst_tone),
            (line, coverage(math("MULTIPLY_ADD", line.thickness, -0.5, abs(turned["Y"])), Some(line.thickness), 0.0, pixel) * line_left, line_tone),
            (ring, coverage(math("MULTIPLY_ADD", ring.width, -0.5, abs(across)), Some(ring.width), ring.softness, pixel), math("ADD", across / ring.width, 0.5, clamp=True)),
        )

        def summed(emitters: tuple[Callable[[Expr], Expr], ...]) -> Expr:
            *emits, ghost = emitters
            first, *rest = (switch(part.use, (0.0, 0.0, 0.0), vector_math("SCALE", emit(tone), weight)) for (part, weight, tone), emit in zip(drawn, emits, strict=True))
            ghosts = switch(self.ghosts.use, (0.0, 0.0, 0.0), self.ghosts.lit(axis, frame.point - center, self.seed, ghost))
            return mix(1.0, inputs.color, vector_math("SCALE", sum(rest, first) + ghosts, visible), blend="ADD")

        return accumulated(part.light.emitter(inputs.config) for part in (self.hotspot, burst, line, ring, self.ghosts)).map(summed)

    requested = staticmethod(depth_precise)


# --- [OPERATIONS] -----------------------------------------------------------------------


def source_checked(field: object, addon: Addon, scene: bpy.types.Scene, entry: Option[bpy.types.SceneCompositorEffect]) -> Outcome[None]:
    """Checks the source an entry holds in a field of its record."""

    def checked(held: bpy.types.SceneCompositorEffect) -> Outcome[None]:
        return captured(addon, held).map(valued).bind(lambda values: decode_controls(LightSource(), values, field)).bind(lambda source: source.checked(scene))

    return entry.map(checked).default_value(Ok(None))


# --- [COMPOSITION] ----------------------------------------------------------------------

light_rays: Final = CompositorEffect(
    LightRays, synonyms=("god rays", "sun beams", "sunbeams", "light shafts", "crepuscular rays", "volumetric light"), check=Some(partial(source_checked, LightRays.source))
)
lens_flare: Final = CompositorEffect(
    LensFlare, synonyms=("flare", "starburst", "halo", "ghosts", "anamorphic", "streak", "sun flare", "optical flare"), check=Some(partial(source_checked, LensFlare.source))
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LensFlare", "LightRays", "lens_flare", "light_rays"]
