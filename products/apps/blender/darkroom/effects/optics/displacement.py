"""Displacement fields composed into one warp in the compositor and sampled with anisotropic filtering: twirl, waves, turbulence, sphere, luminance, bubbles, image maps, glass, and raindrops, heights blurred and differentiated one pixel each way."""

from enum import auto, Enum
from functools import partial, reduce
from math import pi, tau
from operator import add
from pathlib import Path
from typing import Annotated, Final, override

import bpy
from expression import Ok, Some
import msgspec
import PyOpenColorIO

from rasm.compositing.color.transforms import with_alpha
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.inputs import path_key
from rasm.compositing.effects.installation import CompositorEffect, precise
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.compositing.operations.coordinates import Border, dimensions, extended, FrameSpace, uv_mapped
from rasm.compositing.operations.filters import blurred
from rasm.compositing.operations.masks import luminance
from rasm.compositing.operations.motion import CLOCK, Clock, clocked, hashed, origin, SEED
from rasm.compositing.operations.procedural import bases, Basis, Perlin, textured
from rasm.compositing.operations.shapes import PROFILE, profiled
from rasm.compositing.panels.fields import FilePath
from rasm.image_data.settings import ImageSettings
from rasm.nodes.controls.images import Loaded
from rasm.nodes.expressions.array_api import EXPRESSIONS
from rasm.nodes.expressions.choices import switched, where
from rasm.nodes.expressions.regions import repeat_zone
from rasm.nodes.expressions.terms import Expr, math, mixed, positive, rotated, Scalar, vector, xyz
from rasm.nodes.expressions.textures import Noise
from rasm.nodes.interfaces.declarations import Interface, InterfacePanel
from rasm.nodes.interfaces.menus import MenuItem, MenuItems
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.stock import StockInput
from rasm.rasters.arithmetic import smoothstep
from rasm.rasters.color.processors import GRAY
from rasm.rasters.sampling.integration import placement, Population
from rasm.rasters.sampling.noise import stream
from rasm.records.faults import combined, Outcome

from ..grade.exposure import LATER, later

# --- [VALUES] ---------------------------------------------------------------------------

CENTER: Final = Socket(key="center", kind=bpy.types.NodeSocketVector2D, description="Point the field centers on in frame fractions", default_value=(0.5, 0.5))
TURN: Final = Socket(key="angle", kind=bpy.types.NodeSocketFloatAngle, description="Counterclockwise turn at center", default_value=6.1)
REACH: Final = Socket(key="radius", kind=bpy.types.NodeSocketFloat, description="Distance where the turn reaches zero over greater frame side", min_value=0.0, default_value=0.5)
FALLOFF: Final = Socket(key="falloff", kind=bpy.types.NodeSocketFloat, description="Radial falloff power", min_value=0.0, default_value=1.0)
ARMS: Final = Socket(key="arms", kind=bpy.types.NodeSocketInt, description="Angular turn lobes, uniform at zero", min_value=0)
ARM_OFFSET: Final = Socket(key="arm_offset", kind=bpy.types.NodeSocketFloatAngle, description="Angular lobe turn")
AMPLITUDE: Final = Socket(key="amplitude", kind=bpy.types.NodeSocketFloat, description="Farthest offset over greater frame side", min_value=0.0, default_value=0.02)
WAVELENGTH: Final = Socket(key="wavelength", kind=bpy.types.NodeSocketFloat, description="Distance between crests over greater frame side", min_value=0.0, default_value=tau / (20.0 * 2.0**0.5))
DIRECTION: Final = Socket(key="direction", kind=bpy.types.NodeSocketFloatAngle, description="Wave travel direction")
PHASE: Final = Socket(key="phase", kind=bpy.types.NodeSocketFloatAngle, description="Wave phase offset")
WAVELENGTH_VARIATION: Final = Socket(key="wavelength", kind=bpy.types.NodeSocketFloat, description="Share each wavelength shrinks below maximum", min_value=0.0, max_value=0.999)
AMPLITUDE_VARIATION: Final = Socket(key="amplitude", kind=bpy.types.NodeSocketFloatFactor, description="Share each amplitude shrinks below maximum")
SPREAD: Final = Socket(key="spread", kind=bpy.types.NodeSocketFloatAngle, description="Angular span of wave directions")
AXES: Final = Socket(key="axes", kind=bpy.types.NodeSocketVector2D, description="Signed displacement multiplier per axis", default_value=(1.0, 1.0))
FRONT_REACH: Final = Socket(key="radius", kind=bpy.types.NodeSocketFloat, description="Circular front reach over greater frame side", min_value=0.0, default_value=0.5)
BULGE: Final = Socket(key="radius", kind=bpy.types.NodeSocketFloat, description="Sphere radius over greater frame side", min_value=0.0, default_value=0.15)
AMOUNT: Final = Socket(key="amount", kind=bpy.types.NodeSocketFloat, description="Bulge above zero, pinch below zero", min_value=-1.0, max_value=1.0, default_value=0.1)
SHARES: Final = Socket(key="axes", kind=bpy.types.NodeSocketVector2D, description="Bulge share per axis", min_value=0.0, max_value=1.0, default_value=(1.0, 1.0))
INTERPOLATION: Final = Socket(key="interpolation", kind=StockInput(node=bpy.types.CompositorNodeMapUV, input="Interpolation"), default_value="Anisotropic")
WAVE_CLOCK: Final = InterfacePanel.of(CLOCK.key, Clock(speed=0.7968))
VARIATION: Final = InterfacePanel.of("variation", Interface(inputs=(WAVELENGTH_VARIATION, AMPLITUDE_VARIATION)), description="Random shrink of each superposed crest below the maximum")
TURBULENCE_CLOCK: Final = InterfacePanel.of(CLOCK.key, Clock(speed=0.4992))
TWIRL: Final = InterfacePanel.of("twirl", Interface(inputs=(CENTER, REACH, TURN, FALLOFF, ARMS, ARM_OFFSET)), description="Turn about a center with a smooth falloff", toggle=Some(False))
SPHERE: Final = InterfacePanel.of("sphere", Interface(inputs=(CENTER, BULGE, AMOUNT, SHARES)), description="Bulge or pinch inside a circle", toggle=Some(False))
LUMA_AMPLITUDE: Final = Socket(key="amplitude", kind=bpy.types.NodeSocketFloat, description="Offset approached by bright content, black moving against it", min_value=0.0, default_value=0.02)
LUMA_DIRECTION: Final = Socket(key="direction", kind=bpy.types.NodeSocketFloatAngle, description="Direction bright content moves")
SOFTNESS: Final = Socket(key="softness", kind=bpy.types.NodeSocketFloat, description="Height blur radius over greater frame side", min_value=0.0, default_value=0.015)
SPAN: Final = Socket(key="softness", kind=bpy.types.NodeSocketFloat, description="Height blur and finite-difference span, no displacement at zero", min_value=0.0, default_value=0.015)
STRENGTH: Final = Socket(key="amplitude", kind=bpy.types.NodeSocketFloat, description="Refraction strength", min_value=0.0, default_value=0.02)
MAP_AXES: Final = Socket(key="axes", kind=bpy.types.NodeSocketVector2D, description="Signed offset per axis", default_value=(0.02, 0.02))
ROTATION: Final = Socket(key="rotation", kind=bpy.types.NodeSocketFloatAngle, description="Map and displacement axes turn")
TILE: Final = Socket(key="value", kind=bpy.types.NodeSocketVector2D, description="Map tile size over greater frame side", default_value=(1.0, 1.0))
TILING: Final = InterfacePanel.of("tile", Interface(inputs=(TILE,)), description="Map tile size, the map spanning the frame when off", toggle=Some(False))
SIZE: Final = Socket(key="size", kind=bpy.types.NodeSocketFloat, description="Glass cell width over greater frame side", min_value=0.0, default_value=0.1)
SLOPE: Final = Socket(key="strength", kind=bpy.types.NodeSocketFloat, description="Signed displacement per unit slope in glass-cell coordinates", default_value=0.02)
GLASS_BLUR: Final = Socket(key="blur", kind=bpy.types.NodeSocketFloat, description="Refracted image blur radius over greater frame side", min_value=0.0)
INVERSION: Final = Socket(key="refraction", kind=bpy.types.NodeSocketFloat, description="Scene radii each drop shows inverted", min_value=0.0, default_value=2.0)
DROP_BLUR: Final = Socket(key="blur", kind=bpy.types.NodeSocketFloat, description="View blur radius inside each drop over greater frame side", min_value=0.0, default_value=0.0076)
SLANT: Final = Socket(key="direction", kind=bpy.types.NodeSocketFloatAngle, description="Drop fall slant from straight down")
TRAILS: Final = Socket(key="trails", kind=bpy.types.NodeSocketFloatFactor, description="Trail height behind each drop")
TRAIL_SLOPE: Final = Socket(key="strength", kind=bpy.types.NodeSocketFloat, description="Signed refraction through trail height")
TRAIL_SOFTNESS: Final = Socket(key="softness", kind=bpy.types.NodeSocketFloat, description="Trail height blur radius over greater frame side", min_value=0.0, default_value=0.015)
DROPS: Final = InterfacePanel.of("drops", Population(spacing=1.0 / (2.0 * 3.8), size=0.5, spread=0.0, softness=0.05), description="Drops placed one per cell at most")
RAIN_CLOCK: Final = InterfacePanel.of(CLOCK.key, Clock(speed=0.010008 * 2.0 * 3.8))
LUMA: Final = InterfacePanel.of("luma", Interface(inputs=(LUMA_AMPLITUDE, LUMA_DIRECTION, SOFTNESS)), description="Bright and dark content moving apart", toggle=Some(False))
BUBBLES: Final = InterfacePanel.of("bubbles", Interface(inputs=(STRENGTH, SPAN)), description="Refraction through frame luminance height", toggle=Some(False))
MAP: Final = InterfacePanel.of("map", Interface(inputs=(MAP_AXES, ROTATION, SOFTNESS), panels=(TILING,)), description="Image-driven offsets or absolute coordinates", toggle=Some(False))
RAINDROPS: Final = InterfacePanel.of(
    "raindrops",
    Interface(inputs=(INVERSION, DROP_BLUR, SLANT, TRAILS, SEED, TRAIL_SLOPE, TRAIL_SOFTNESS), panels=(DROPS, RAIN_CLOCK)),
    description="Drops on lens showing scene inverted",
    toggle=Some(False),
)

# --- [TYPES] ----------------------------------------------------------------------------


class Front(Enum):
    """Traveling bands or circular waves with radial and tangential motion."""

    LINEAR = auto()
    RADIAL = auto()
    ZIGZAG = auto()
    POND = auto()


FRONT: Final = Socket(
    key="front", kind=bpy.types.NodeSocketMenu, description="Wave front shape and displacement direction", default_value=MenuItem.of(Front.LINEAR).name, items=MenuItems.of(Front).items
)


class MapReading(Enum):
    """Source image reading as a coordinate field."""

    GRADIENT = auto()
    LUMA = auto()
    OFFSETS = auto()
    COORDINATES = auto()


class Surface(Enum):
    """Periodic glass heights and a stochastic frosted height."""

    BLOCKS = auto()
    CANVAS = auto()
    FROSTED = auto()
    TINY_LENS = auto()


SURFACE: Final = Socket(key="surface", kind=bpy.types.NodeSocketMenu, description="Glass height function", default_value=MenuItem.of(Surface.FROSTED).name, items=MenuItems.of(Surface).items)


class Crests(msgspec.Struct, frozen=True):
    """Shift summed over waves, along straight crests and across round ones."""

    linear: Expr
    circular: Expr


class Displacement(CompositorRecord, frozen=True, kw_only=True):
    """Composes geometric, image-driven, glass, and falling-drop displacement fields into one warp, holding the superposed wave count, the turbulence basis, the map file and reading, and the borders."""

    waves: Annotated[int, msgspec.Meta(ge=1, description="Waves superposed with equal total weight")] = 1
    turbulence: Basis = Perlin(texture=Noise(noise_dimensions="4D", scale=2.0))
    map_source: FilePath | None = None
    map_reading: MapReading = MapReading.OFFSETS
    extension_x: Border = Border.CLAMP
    extension_y: Border = Border.CLAMP

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Samples the entry input at each point less the summed toggled displacement, drops mixing their inverted, blurred view over the glass view."""
        frame, color = shell.space, shell.color

        def sample(source: Expr, point: Expr, coverage: Scalar) -> Expr:
            uv = frame.sampled(point / frame.extent)
            return extended(source, xyz(uv["X"], uv["Y"], coverage), (self.extension_x, self.extension_y), clipped=True, interpolation=shell.input(INTERPOLATION))

        twirl = partial(shell.input, TWIRL)
        arm = frame.point - vector("MULTIPLY", twirl(CENTER), frame.extent)
        falling = smoothstep(math("SUBTRACT", 1.0, math("POWER", vector("LENGTH", arm) / twirl(REACH), 1.0 / twirl(FALLOFF)), clamp=True))
        lobed = math("COSINE", twirl(ARMS) * (math("ARCTAN2", arm["Y"], arm["X"]) - twirl(ARM_OFFSET))) * 0.5 + 0.5
        twirled = arm - rotated(arm, -twirl(TURN) * falling * lobed)

        wave, varied, count = partial(shell.input, WAVE), partial(shell.input, WAVE.panel(VARIATION.key)), self.waves
        outward = frame.point - vector("MULTIPLY", wave(CENTER), frame.extent)
        travel = vector("LENGTH", outward)
        spoke = vector("NORMALIZE", outward)
        tangent = xyz(-spoke["Y"], spoke["X"])
        envelope = math("MAXIMUM", 1.0 - travel / wave(FRONT_REACH), 0.0)
        shift = wave(PHASE) / tau - clocked(shell.input, WAVE.panel(WAVE_CLOCK.key))

        def crest(index: Expr, held: Crests) -> Crests:
            draw = hashed(wave(SEED), float(stream(WAVE.key)), 0.0, index)
            wavelength = wave(WAVELENGTH) * (1.0 - varied(WAVELENGTH_VARIATION) * draw["Red"])
            amplitude = wave(AMPLITUDE) * (1.0 - varied(AMPLITUDE_VARIATION) * draw["Green"]) / float(count)
            heading = wave(DIRECTION) + wave(SPREAD) * ((index - (count - 1.0) / 2.0) / max(count - 1, 1))
            along = xyz(math("COSINE", heading), math("SINE", heading))
            phase = shift + (draw["Blue"] if count > 1 else 0.0)
            linear = vector("DOT_PRODUCT", frame.point - frame.extent * 0.5, along) / wavelength + phase
            straight, round_ = profiled(wave, (linear, travel / wavelength + phase))
            normal = xyz(-along["Y"], along["X"])
            return Crests(linear=held.linear + vector("SCALE", normal, amplitude * (straight * 2.0 - 1.0)), circular=held.circular + amplitude * (round_ * 2.0 - 1.0) * envelope)

        crests = repeat_zone(count, Crests(linear=xyz(), circular=positive(0.0)), crest)
        rounds = crests.circular
        fronts = {
            Front.LINEAR: crests.linear,
            Front.RADIAL: vector("SCALE", spoke, rounds),
            Front.ZIGZAG: vector("SCALE", tangent, rounds),
            Front.POND: vector("SCALE", (spoke + tangent) * 0.5**0.5, rounds),
        }
        waved = vector("MULTIPLY", shell.menu(WAVE, FRONT, cases={MenuItem.of(front): held for front, held in fronts.items()}), wave(AXES))

        turbulence = partial(shell.input, TURBULENCE)
        (across, _), (up, _) = textured(
            shell,
            TURBULENCE.panel(BASIS.key),
            self.turbulence,
            frame.point,
            clocked(shell.input, TURBULENCE.panel(TURBULENCE_CLOCK.key)),
            turbulence(SEED),
            streams=(stream(Displacement.turbulence, 0), stream(Displacement.turbulence, 1)),
        )
        turbulent = vector("MULTIPLY", xyz(across * 2.0 - 1.0, up * 2.0 - 1.0), turbulence(AXES)) * turbulence(AMPLITUDE)

        sphere = partial(shell.input, SPHERE)
        amount = sphere(AMOUNT)
        bulge = vector("MULTIPLY", frame.point - vector("MULTIPLY", sphere(CENTER), frame.extent), sphere(SHARES))
        radial = vector("LENGTH", bulge) / sphere(BULGE)
        bounded = math("MINIMUM", radial, 1.0)
        target = switched(amount < 0.0, math("ARCSINE", bounded) * (2.0 / pi), math("SINE", bounded * (pi / 2.0)))
        bulged = vector("SCALE", bulge, -abs(amount) * ((target - bounded) / bounded) * (radial < 1.0))

        glass = partial(shell.input, GLASS)
        size = glass(SIZE)
        cell = frame.point / size
        fraction = vector("FRACTION", cell)
        centered = xyz(fraction["X"] - 0.5, fraction["Y"] - 0.5)
        frosted = Noise(noise_dimensions="2D", scale=1.0).node(cell + origin(glass(SEED), float(stream(GLASS.key))))
        heights = {
            MenuItem.of(Surface.BLOCKS): (1.0 - abs(fraction["X"] * 2.0 - 1.0) ** 4.0) * (1.0 - abs(fraction["Y"] * 2.0 - 1.0) ** 4.0),
            MenuItem.of(Surface.CANVAS): math("SINE", cell["X"] * tau) * math("SINE", cell["Y"] * tau) * 0.5 + 0.5,
            MenuItem.of(Surface.FROSTED): frosted,
            MenuItem.of(Surface.TINY_LENS): math("SQRT", math("MAXIMUM", 1.0 - vector("DOT_PRODUCT", centered, centered) * 4.0, 0.0)),
        }
        level = softened(shell.menu(GLASS, SURFACE, cases=heights), frame.pixel_size(glass(SOFTNESS)))
        glass_offset, glass_source = vector("SCALE", slope(level, frame), glass(SLOPE) * size), blurred(color, frame.pixel_size(glass(GLASS_BLUR)))

        rain = partial(shell.input, RAINDROPS)

        def drops(field: object) -> Expr:
            return rain(DROPS.socket(field))

        spacing, softness, slant = drops(Population.spacing), drops(Population.softness), rain(SLANT)
        falling_point = rotated(frame.point, slant) + xyz(0.0, clocked(shell.input, RAINDROPS.panel(RAIN_CLOCK.key)) * spacing)
        site = vector("FLOOR", falling_point / spacing)
        primary, secondary = (hashed(rain(SEED), float(stream(RAINDROPS.key, index)), site["X"], site["Y"]) for index in range(2))
        draws = (primary["Red"], primary["Green"], primary["Blue"], secondary["Red"], secondary["Green"], secondary["Blue"])
        x, y, drop_radius, gain = placement(
            (site["X"], site["Y"]), draws, EXPRESSIONS.exp2, spacing=spacing, diameter=spacing * drops(Population.size), variation=drops(Population.variation), spread=drops(Population.spread)
        )
        present = primary["Red"] < drops(Population.density)
        from_drop = falling_point - xyz(x, y)

        def edged(distance: Expr) -> Expr:
            return switched(softness, distance < 1.0, smoothstep(math("DIVIDE", 1.0 - distance, softness, clamp=True)))

        drop = edged(vector("LENGTH", from_drop) / drop_radius)
        lag = rain(TRAILS) * where(from_drop["Y"] > 0.0, 0.0, math("MAXIMUM", 1.0 + from_drop["Y"] / (y - site["Y"] * spacing), 0.0))
        sideways = abs(from_drop["X"]) / (drop_radius * 0.5)
        trail = lag * (1.0 - drop) * math("SQRT", math("MAXIMUM", 1.0 - sideways * sideways, 0.0)) * present
        inversion = vector("SCALE", rotated(from_drop, slant, inverted=True), (1.0 + rain(INVERSION)) * (drop > 0.0) * present)
        trail_slope = vector("SCALE", slope(softened(trail, frame.pixel_size(rain(TRAIL_SOFTNESS))), frame), rain(TRAIL_SLOPE) * spacing)
        drop_coverage, inside, drop_source = math("MAXIMUM", drop, lag * edged(sideways)) * gain * present, inversion + trail_slope, blurred(color, frame.pixel_size(rain(DROP_BLUR)))

        mapping = partial(shell.input, MAP)
        turn, tiled, step = mapping(ROTATION), mapping(TILING), 1.0 / frame.greater
        plane = (
            Expr(
                kind=bpy.types.CompositorNodeImage,
                content=Some(
                    Loaded(
                        path=Path(self.map_source), settings=ImageSettings(colorspace=PyOpenColorIO.ROLE_DATA) if self.map_reading in {MapReading.OFFSETS, MapReading.COORDINATES} else ImageSettings()
                    )
                ),
                socket="Image",
                socket_type=bpy.types.NodeSocketColor,
            )
            if self.map_source is not None
            else color
        )

        def at(image: Expr, point: Expr, socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketColor) -> Expr:
            local = rotated(point, turn, inverted=True)
            tile = switched(tiled, local / frame.extent, vector("FRACTION", local / mapping(TILING, TILE)))
            return uv_mapped(image, tile if self.map_source is not None else frame.sampled(tile), extension=("Extend", "Extend"), socket_type=socket_type)

        def turned(field: Expr) -> tuple[Expr, Scalar]:
            return rotated(vector("MULTIPLY", vector("MULTIPLY", field, mapping(MAP_AXES)), frame.extent), turn), 1.0

        def leveled(luminance: Expr) -> tuple[Expr, Scalar]:
            blur = vector("MULTIPLY", dimensions(plane), mapping(SOFTNESS) / switched(tiled, frame.extent, mapping(TILING, TILE)))
            lifted = softened(luma_height(luminance, shell.input(LATER)), blur)
            match self.map_reading:
                case MapReading.GRADIENT:
                    return turned(
                        xyz(
                            *(
                                (at(lifted, frame.point + delta, bpy.types.NodeSocketFloat) - at(lifted, frame.point - delta, bpy.types.NodeSocketFloat)) / (step * 2.0)
                                for delta in (xyz(step), xyz(0.0, step))
                            )
                        )
                    )
                case _:
                    held = at(lifted, frame.point, bpy.types.NodeSocketFloat) * 2.0 - 1.0
                    return turned(xyz(held, held))

        texel = at(plane, frame.point)

        def mapped(reading: MapReading) -> Outcome[tuple[Expr, Scalar]]:
            match reading:
                case MapReading.OFFSETS:
                    return Ok(turned(xyz(texel["Red"] * 2.0 - 1.0, texel["Green"] * 2.0 - 1.0)))
                case MapReading.COORDINATES:
                    return Ok((frame.point - rotated(vector("MULTIPLY", xyz(texel["Red"], texel["Green"]), frame.extent), turn), texel["Blue"]))
                case MapReading.GRADIENT | MapReading.LUMA:
                    return luminance(shell.config, plane).map(leveled)

        def composed(luminance: Expr, reading: tuple[Expr, Scalar]) -> Expr:
            map_offset, map_coverage = reading
            height = luma_height(luminance, shell.input(LATER))
            luma, bubbles = partial(shell.input, LUMA), partial(shell.input, BUBBLES)
            angle, span = luma(LUMA_DIRECTION), bubbles(SPAN)
            terms = (
                (TWIRL, twirled),
                (WAVE, waved),
                (TURBULENCE, turbulent),
                (SPHERE, bulged),
                (LUMA, vector("SCALE", xyz(math("COSINE", angle), math("SINE", angle)), (softened(height, frame.pixel_size(luma(SOFTNESS))) * 2.0 - 1.0) * luma(LUMA_AMPLITUDE))),
                (BUBBLES, vector("SCALE", difference(softened(height, frame.pixel_size(span)), frame, span), -bubbles(STRENGTH))),
                (GLASS, glass_offset),
                (MAP, map_offset),
            )
            offset = reduce(add, (switched(shell.input(panel), (0.0, 0.0, 0.0), term) for panel, term in terms))
            coverage = switched(shell.input(MAP), 1.0, map_coverage)
            seen = sample(switched(shell.input(GLASS), color, glass_source), frame.point - offset, coverage)
            dropped = sample(drop_source, frame.point - offset - inside, coverage)
            return switched(shell.input(RAINDROPS), seen, with_alpha(mixed(drop_coverage, seen, dropped), mixed(drop_coverage, seen["Alpha"], dropped["Alpha"])))

        return combined(luminance(shell.config, color), mapped(self.map_reading)).map(composed)

    requested = staticmethod(precise)


# --- [OPERATIONS] -----------------------------------------------------------------------


def luma_height(luminance: Scalar, gain: Expr) -> Expr:
    """Height in [0, 1) of scene-linear luminance under the keyed gain of later exposure, middle gray at one half."""
    positive = math("MAXIMUM", luminance, 0.0)
    return positive / (positive + GRAY / gain)


softened: Final = partial(blurred, socket_type=bpy.types.NodeSocketFloat)


def difference(image: Expr, frame: FrameSpace, span: Scalar) -> Expr:
    """Central difference of a height image along each axis, `span` each way."""

    def sampled(point: Expr) -> Expr:
        return uv_mapped(image, frame.sampled(point / frame.extent), extension=("Extend", "Extend"), socket_type=bpy.types.NodeSocketFloat)

    return xyz(*(sampled(frame.point + shift) - sampled(frame.point - shift) for shift in (xyz(span), xyz(0.0, span))))


def slope(image: Expr, frame: FrameSpace) -> Expr:
    """Central-difference gradient of a height image per greater-side unit, one pixel each way."""
    return vector("SCALE", difference(image, frame, 1.0 / frame.greater), frame.greater * 0.5)


# --- [COMPOSITION] ----------------------------------------------------------------------

WAVE: Final = InterfacePanel.of(
    "wave",
    Interface(inputs=(FRONT, *PROFILE.inputs, AMPLITUDE, WAVELENGTH, DIRECTION, PHASE, SPREAD, AXES, CENTER, FRONT_REACH, SEED), panels=(VARIATION, WAVE_CLOCK)),
    description="Ripple across traveling periodic wave fronts",
    toggle=Some(False),
)
GLASS: Final = InterfacePanel.of("refraction", Interface(inputs=(SURFACE, SIZE, SLOPE, SOFTNESS, GLASS_BLUR, SEED)), description="Refraction through glass height", toggle=Some(False))
BASIS: Final = bases("basis", Displacement().turbulence, "Noise sampled per displacement axis")
TURBULENCE: Final = InterfacePanel.of(
    "turbulence", Interface(inputs=(AMPLITUDE, AXES, SEED), panels=(BASIS, TURBULENCE_CLOCK)), description="Movement along evolving procedural noise", toggle=Some(False)
)
displacement: Final = CompositorEffect(
    Displacement,
    interface=Interface(inputs=(LATER, INTERPOLATION), panels=(TWIRL, WAVE, TURBULENCE, SPHERE, LUMA, BUBBLES, RAINDROPS, MAP, GLASS)),
    mix=Mix.RESULT,
    synonyms=("displace", "warp", "distort", "twirl", "swirl", "ripple", "wave", "turbulence", "bulge", "pinch", "spherize", "glass", "frosted glass", "raindrops", "refraction", "displacement map"),
    main=path_key(WAVE, AMPLITUDE),
    usual=(0.005, 0.05),
    animates=Some(later),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MapReading", "displacement"]
