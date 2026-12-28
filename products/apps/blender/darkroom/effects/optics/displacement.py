"""Warps that move a picture about itself: twirls, ripples, turbulence, bulges, and offsets read from an image."""

from enum import auto
from math import pi, tau
from pathlib import Path
from typing import Annotated, Final, override

import bpy
from expression import Ok, Some
import msgspec
import PyOpenColorIO

from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.inputs import DerivedInputs
from rasm.compositing.effects.installation import CompositorEffect, precise
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.compositing.operations.coordinates import dimensions, uv_mapped
from rasm.compositing.operations.filters import blurred, gradient
from rasm.compositing.operations.masks import luminance
from rasm.compositing.operations.motion import Clock, hashed
from rasm.compositing.operations.procedural import Perlin, TextureBasis
from rasm.compositing.operations.warping import WarpSampling
from rasm.compositing.operations.waves import Oscillation
from rasm.compositing.panels.fields import FilePath
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.image_data.settings import ImageSettings
from rasm.nodes.expressions.conditions import menu_switch, switch
from rasm.nodes.expressions.textures import Noise
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, math, positive, vector_math, vector_rotate
from rasm.nodes.expressions.zones import repeat_zone
from rasm.nodes.interfaces.sockets import Fixed, PanelToggle
from rasm.nodes.settings.images import FileImage, image_texture
from rasm.rasters.arithmetic import smoothstep
from rasm.rasters.color.processors import GRAY
from rasm.rasters.sampling.noise import Seed, stream
from rasm.records.faults import Outcome
from rasm.records.fields import NonNegative, Unit

from ..grade.exposure import LATER, later

# --- [TYPES] ----------------------------------------------------------------------------

# --- [TWIRL]


class Twirl(CompositorRecord, frozen=True, kw_only=True):
    """Winds the picture around a point, most at the middle."""

    angle: Annotated[Input[float], msgspec.Meta(description="Counterclockwise turn at the middle", extra={"unit": "rad", "usual": (-6.3, 6.3)})] = pi
    radius: Annotated[Input[NonNegative], msgspec.Meta(description="Distance at which the turn ends, over greater frame side")] = 0.5
    falloff: Annotated[Input[NonNegative], msgspec.Meta(description="How far out the turn stays strong", extra={"usual": (0.2, 4.0)})] = 1.0
    center: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Middle in frame fractions")] = (0.5, 0.5)
    arms: Annotated[Input[int], msgspec.Meta(ge=0, description="Sectors that turn while those between them stay, all turning at 0")] = 0
    arm_offset: Annotated[Input[float], msgspec.Meta(description="Turn of the sectors", extra={"unit": "rad"})] = 0.0
    sampling: WarpSampling = WarpSampling()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Turns each point back by the angle its distance leaves."""
        frame = inputs.space
        arm = frame.point - vector_math("MULTIPLY", self.center, frame.extent)
        reach = math("POWER", vector_math("LENGTH", arm) / self.radius, math("DIVIDE", 1.0, self.falloff))
        sector = math("COSINE", (math("ARCTAN2", arm["Y"], arm["X"]) - self.arm_offset) * self.arms) * 0.5 + 0.5
        turn = smoothstep(math("SUBTRACT", 1.0, reach, clamp=True)) * sector * self.angle
        return Ok(self.sampling.warped(inputs.color, arm - vector_rotate(arm, -turn), frame))

    requested = staticmethod(precise)


# --- [WAVES]


class WaveFront(DescribedEnum):
    """Shape of the waves and the way they push."""

    LINEAR = auto(), "Straight waves pushing sideways, as in a flag"
    RADIAL = auto(), "Rings pushing out and in, as from a drop in water"
    ZIGZAG = auto(), "Rings pushing around their middle"
    POND = auto(), "Rings pushing out and around at once"


class WaveVariation(msgspec.Struct, frozen=True, kw_only=True):
    """Difference among waves laid over each other."""

    wavelength: Annotated[Input[float], msgspec.Meta(ge=0.0, le=0.999, description="Share by which a wave may be shorter")] = 0.0
    amplitude: Annotated[Input[Unit], msgspec.Meta(description="Share by which a wave may be weaker")] = 0.0


class Crests(msgspec.Struct, frozen=True):
    """Offsets summed over waves, along straight crests and across round ones."""

    linear: Expr
    circular: Expr


class WaveWarp(CompositorRecord, frozen=True, kw_only=True):
    """Ripples the picture with straight or round waves, traveling if the clock runs."""

    amplitude: Annotated[Input[NonNegative], msgspec.Meta(description="Farthest shift over greater frame side", extra={"usual": (0.002, 0.05)})] = 0.02
    wavelength: Annotated[Input[NonNegative], msgspec.Meta(description="Distance between crests over greater frame side", extra={"usual": (0.02, 0.5)})] = tau / (20.0 * 2.0**0.5)
    front: Annotated[Input[WaveFront], msgspec.Meta(description="Shape of the waves and the way they push")] = WaveFront.LINEAR
    direction: Annotated[Input[float], msgspec.Meta(description="Way straight waves travel, counterclockwise from the right", extra={"unit": "rad"})] = 0.0
    center: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Middle of round waves in frame fractions")] = (0.5, 0.5)
    radius: Annotated[Input[NonNegative], msgspec.Meta(description="Distance at which round waves die out, over greater frame side")] = 0.5
    axes: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Strength of the shift sideways and upward")] = (1.0, 1.0)
    count: Annotated[Input[int], msgspec.Meta(ge=1, description="Waves laid over each other, sharing the amplitude", extra={"usual": (1, 8)})] = 1
    spread: Annotated[Input[float], msgspec.Meta(description="Fan of directions over which straight waves are laid", extra={"unit": "rad"})] = 0.0
    variation: WaveVariation = WaveVariation()
    oscillation: Oscillation = Oscillation(clock=Clock(speed=0.7968))
    seed: Input[Seed] = 0
    sampling: WarpSampling = WarpSampling()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Sums the shifts of every wave, then pushes the picture along the front."""
        frame = inputs.space
        outward = frame.point - vector_math("MULTIPLY", self.center, frame.extent)
        distance, spoke = vector_math("LENGTH", outward), vector_math("NORMALIZE", outward)
        tangent, dying = combine_xyz(-spoke["Y"], spoke["X"]), math("MAXIMUM", 1.0 - distance / self.radius, 0.0)
        several, others = math("GREATER_THAN", self.count, 1.0), math("MAXIMUM", math("SUBTRACT", self.count, 1.0), 1.0)

        def crest(index: Expr, held: Crests) -> Crests:
            draw = hashed(self.seed, float(stream(WaveWarp)), 0.0, index)
            wavelength = (1.0 - draw["Red"] * self.variation.wavelength) * self.wavelength
            amplitude = (1.0 - draw["Green"] * self.variation.amplitude) * self.amplitude / self.count
            heading = math("MULTIPLY_ADD", (index / others - 0.5) * several, self.spread, self.direction)
            along, start = combine_xyz(math("COSINE", heading), math("SINE", heading)), draw["Blue"] * several
            straight, ring = self.oscillation.levels(vector_math("DOT_PRODUCT", frame.point - frame.extent * 0.5, along) / wavelength + start, distance / wavelength + start)
            return Crests(
                linear=held.linear + vector_math("SCALE", combine_xyz(-along["Y"], along["X"]), amplitude * (straight * 2.0 - 1.0)), circular=held.circular + amplitude * (ring * 2.0 - 1.0) * dying
            )

        crests = repeat_zone(self.count, Crests(linear=combine_xyz(), circular=positive(0.0)), crest, key=Some("waves"))
        ways = {WaveFront.RADIAL: spoke, WaveFront.ZIGZAG: tangent, WaveFront.POND: (spoke + tangent) * 0.5**0.5}
        shift = menu_switch(self.front, {WaveFront.LINEAR: crests.linear, **{front: vector_math("SCALE", way, crests.circular) for front, way in ways.items()}})
        return Ok(self.sampling.warped(inputs.color, vector_math("MULTIPLY", shift, self.axes), frame))

    requested = staticmethod(precise)


# --- [TURBULENCE]


class TurbulentDisplace(CompositorRecord, frozen=True, kw_only=True):
    """Pushes the picture about by a drifting texture, as heat haze or water does."""

    amplitude: Annotated[Input[NonNegative], msgspec.Meta(description="Farthest shift over greater frame side", extra={"usual": (0.002, 0.05)})] = 0.02
    axes: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Strength of the shift sideways and upward")] = (1.0, 1.0)
    texture: Annotated[TextureBasis, msgspec.Meta(description="Texture that pushes the picture")] = TextureBasis(perlin=Perlin(texture=Noise(noise_dimensions="4D", scale=2.0)))
    seed: Input[Seed] = 0
    clock: Clock = Clock(speed=0.4992)
    sampling: WarpSampling = WarpSampling()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Reads one pattern for each axis, its middle leaving the picture where it is."""
        frame = inputs.space
        streams = (stream(TurbulentDisplace, 0), stream(TurbulentDisplace, 1))
        (across, _), (up, _) = self.texture.patterns(frame.point, self.clock.time(), self.seed, streams=streams)
        shift = vector_math("MULTIPLY", combine_xyz(across * 2.0 - 1.0, up * 2.0 - 1.0), self.axes)
        return Ok(self.sampling.warped(inputs.color, vector_math("SCALE", shift, self.amplitude), frame))

    requested = staticmethod(precise)


# --- [BULGE]


class Bulge(CompositorRecord, frozen=True, kw_only=True):
    """Swells or pinches a round part of the picture."""

    amount: Annotated[Input[float], msgspec.Meta(ge=-1.0, le=1.0, description="Swelling above zero, pinching below")] = 0.5
    radius: Annotated[Input[NonNegative], msgspec.Meta(description="Radius of the part over greater frame side")] = 0.25
    center: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Middle in frame fractions")] = (0.5, 0.5)
    axes: Annotated[Input[tuple[Unit, Unit]], msgspec.Meta(description="Strength sideways and upward, one of them at 0 making a cylinder")] = (1.0, 1.0)
    sampling: WarpSampling = WarpSampling()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Moves each distance from the middle toward its place on a sphere."""
        frame = inputs.space
        arm = vector_math("MULTIPLY", frame.point - vector_math("MULTIPLY", self.center, frame.extent), self.axes)
        distance = vector_math("LENGTH", arm) / self.radius
        inside = math("MINIMUM", distance, 1.0)
        target = switch(math("LESS_THAN", self.amount, 0.0), math("ARCSINE", inside) * (2.0 / pi), math("SINE", inside * (pi / 2.0)))
        share = (target - inside) / inside * (distance < 1.0) * math("ABSOLUTE", self.amount)
        return Ok(self.sampling.warped(inputs.color, vector_math("SCALE", arm, -share), frame))

    requested = staticmethod(precise)


# --- [MAP]


class MapReading(DescribedEnum):
    """What the colors of a map mean."""

    LUMINANCE = auto(), "Bright parts push one way and dark parts the other"
    SLOPE = auto(), "Brightness is height, and the picture shifts down its slopes as through molded glass"
    RED_GREEN = auto(), "Red shifts sideways and green upward, middle gray leaving the picture where it is"
    ST_MAP = auto(), "Red and green name the place to read, as an ST map from another program does"


class MapTile(msgspec.Struct, frozen=True, kw_only=True):
    """Map repeated over the frame instead of filling it once."""

    use: PanelToggle = False
    size: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Width and height of one copy over greater frame side")] = (1.0, 1.0)


class DisplacementMap(CompositorRecord, frozen=True, kw_only=True):
    """Shifts the picture by the colors of an image, or by its own brightness."""

    amount: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Farthest shift sideways and upward as a share of the frame", extra={"usual": (-0.1, 0.1)})] = (0.02, 0.02)
    image: Annotated[FilePath | None, Fixed, msgspec.Meta(description="Image that shifts the picture, the picture itself without one")] = None
    reading: Annotated[MapReading, Fixed, msgspec.Meta(description="What the colors of the map mean")] = MapReading.LUMINANCE
    rotation: Annotated[Input[float], msgspec.Meta(description="Turn of the map and of the shift", extra={"unit": "rad"})] = 0.0
    softness: Annotated[Input[NonNegative], msgspec.Meta(description="Blur radius of the map's brightness over greater frame side")] = 0.015
    tile: MapTile = MapTile()
    sampling: WarpSampling = WarpSampling()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Lays the map over the frame and turns its colors into shifts, or into places to read."""
        frame, color, turn, tile = inputs.space, inputs.color, self.rotation, self.tile
        data = self.reading in {MapReading.RED_GREEN, MapReading.ST_MAP}
        plane = color if self.image is None else image_texture(FileImage(path=Path(self.image), settings=ImageSettings(colorspace=PyOpenColorIO.ROLE_DATA) if data else ImageSettings()))

        def read(image: Expr, socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketColor) -> Expr:
            """An image laid over the frame, turned and repeated."""
            local = vector_rotate(frame.point, turn, inverted=True)
            place = vector_math("ADD", switch(tile.use, local / frame.extent, vector_math("FRACTION", local / tile.size)), (0.0, 0.0, 1.0))
            return uv_mapped(image, frame.sampled(place) if self.image is None else place, extension=("Extend", "Extend"), socket_type=socket_type)

        def shifted(field: Expr, coverage: Input[float] = 1.0) -> Expr:
            return self.sampling.warped(color, field, frame, coverage=coverage)

        def pushed(field: Expr) -> Expr:
            return shifted(vector_rotate(vector_math("MULTIPLY", vector_math("MULTIPLY", field, self.amount), frame.extent), turn))

        def leveled(level: Expr) -> Expr:
            blur = vector_math("MULTIPLY", dimensions(plane), vector_math("DIVIDE", combine_xyz(self.softness, self.softness), switch(tile.use, frame.extent, tile.size)))
            height = blurred(luma_height(level, inputs.input(LATER)), blur, socket_type=bpy.types.NodeSocketFloat)
            laid = read(height, bpy.types.NodeSocketFloat)
            if self.reading is MapReading.SLOPE:
                return pushed(gradient(laid, frame, 1.0 / frame.greater))
            held = laid * 2.0 - 1.0
            return pushed(combine_xyz(held, held))

        match self.reading:
            case MapReading.LUMINANCE | MapReading.SLOPE:
                return luminance(inputs.config, plane).map(leveled)
            case MapReading.RED_GREEN:
                texel = read(plane)
                return Ok(pushed(combine_xyz(texel["Red"] * 2.0 - 1.0, texel["Green"] * 2.0 - 1.0)))
            case MapReading.ST_MAP:
                texel = read(plane)
                return Ok(shifted(frame.point - vector_rotate(vector_math("MULTIPLY", combine_xyz(texel["Red"], texel["Green"]), frame.extent), turn), texel["Blue"]))

    requested = staticmethod(precise)


# --- [OPERATIONS] -----------------------------------------------------------------------


def luma_height(level: Expr, gain: Expr) -> Expr:
    """Height from 0 to 1 of scene-linear luminance under the exposure still to come, middle gray at one half."""
    lit = positive(level)
    return lit / (lit + GRAY / gain)


# --- [COMPOSITION] ----------------------------------------------------------------------

twirl: Final = CompositorEffect(Twirl, category="Transform", mix=Mix.RESULT, synonyms=("swirl", "whirl", "spin", "vortex", "twist", "warp"))
wave_warp: Final = CompositorEffect(WaveWarp, category="Transform", mix=Mix.RESULT, synonyms=("ripple", "wave", "water", "pond", "zigzag", "flag", "warp", "distort", "wiggle"))
turbulent_displace: Final = CompositorEffect(
    TurbulentDisplace, category="Transform", mix=Mix.RESULT, synonyms=("turbulence", "heat haze", "heat distortion", "underwater", "noise warp", "wobble", "distort")
)
bulge: Final = CompositorEffect(Bulge, category="Transform", mix=Mix.RESULT, synonyms=("pinch", "spherize", "sphere", "magnify", "fisheye", "punch", "warp"))
displacement_map: Final = CompositorEffect(
    DisplacementMap,
    category="Transform",
    mix=Mix.RESULT,
    synonyms=("displace", "displacement", "st map", "uv map", "distortion map", "refraction", "bubbles", "luma displacement", "emboss warp"),
    derives=(DerivedInputs(of=lambda _addon, _scene, _entry: Ok({}), sockets=(LATER,)),),
    animates=Some(later),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Bulge", "DisplacementMap", "MapReading", "TurbulentDisplace", "Twirl", "WaveFront", "WaveWarp", "bulge", "displacement_map", "turbulent_displace", "twirl", "wave_warp"]
