"""Light shafts and lens flares generated about a frame position or a bound scene object seen through the camera."""

from collections.abc import Callable, Mapping
from enum import auto, Enum
from functools import partial
from itertools import starmap
from math import tau
from typing import Annotated, Final, override

import bpy
from expression import Ok, Option, Some
import msgspec

from rasm.addons.lifecycle.identity import Identity
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.inputs import captured, chosen, entry_input, path_key, valued
from rasm.compositing.effects.installation import CompositorEffect, depth_precise
from rasm.compositing.effects.records import CompositorRecord
from rasm.compositing.operations.coordinates import dimensions
from rasm.compositing.operations.emission import Emission, emission, emitted, emitter, Gradient, Tint
from rasm.compositing.operations.filters import glare, highlight, HIGHLIGHTS
from rasm.compositing.operations.motion import CLOCK, Clock, clocked, hashed, SEED
from rasm.compositing.operations.optics import Sighted
from rasm.compositing.operations.procedural import bases, Basis, Perlin, textured
from rasm.compositing.operations.shapes import coverage, rotated
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.conditions import Present
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.nodes.controls.ramps import Ramp, Stop
from rasm.nodes.expressions.array_api import EXPRESSIONS
from rasm.nodes.expressions.choices import switched
from rasm.nodes.expressions.regions import repeat_zone
from rasm.nodes.expressions.terms import Expr, math, mixed, Scalar, Term, vector, xyz
from rasm.nodes.expressions.textures import Noise
from rasm.nodes.interfaces.declarations import Interface, InterfacePanel
from rasm.nodes.interfaces.menus import MenuItem, MenuItems
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.stock import StockInput
from rasm.rasters.geometry.apertures import Aperture
from rasm.rasters.geometry.lenses import fringed
from rasm.rasters.sampling.noise import stream
from rasm.records.faults import accumulated, combined, Outcome, paired
from rasm.render_outputs.view_layers.passes import PassRequest
from rasm.scene_editing.cameras.settings import camera_type

# --- [TYPES] ----------------------------------------------------------------------------


class Grading(Enum):
    """Ghost color sampled per aperture image or continuously along axis."""

    INSTANCE = auto()
    AXIS = auto()


class Kind(Enum):
    """Source at a frame position, needing no camera or depth, or at a bound scene object."""

    FRAME_POSITION = auto()
    OBJECT = auto()


class Reading(Enum):
    """Bound object read as a location, or as the direction toward a light at infinity."""

    POSITION = auto()
    DIRECTION = auto()


# --- [CONSTANTS] ------------------------------------------------------------------------

# --- [SOURCES]

LIGHT: Final[Key] = "emission"
STREAKS: Final[Key] = "basis"
KIND: Final = Socket(key="kind", kind=bpy.types.NodeSocketMenu, description="Frame position or bound scene object", default_value=MenuItem.of(Kind.FRAME_POSITION).name, items=MenuItems.of(Kind).items)
POSITION: Final = Socket(key="position", kind=bpy.types.NodeSocketVector2D, description="Source in frame fractions", default_value=(0.3, 0.6))
BOUND: Final = Socket(key="object", kind=bpy.types.NodeSocketObject, description="Bound scene object")
READING: Final = Socket(
    key="reading", kind=bpy.types.NodeSocketMenu, description="Location or local +Z toward distant light", default_value=MenuItem.of(Reading.POSITION).name, items=MenuItems.of(Reading).items
)
OCCLUSION: Final = Socket(key="occlusion", kind=bpy.types.NodeSocketBool, description="Nearer surfaces hide source", default_value=True)
SOURCE: Final = InterfacePanel.of("source", Interface(inputs=(KIND, POSITION, BOUND, READING, OCCLUSION)), description="Frame position or bound scene object the light comes from")

# --- [RAYS]

THRESHOLD, SMOOTHNESS = HIGHLIGHTS.inputs
LENGTH: Final = Socket(key="length", kind=bpy.types.NodeSocketFloat, description="Longest march over greater frame side", min_value=0.0, default_value=0.5)
JITTER: Final = Socket(key="jitter", kind=StockInput(node=bpy.types.CompositorNodeGlare, input="Jitter"))
COLOR: Final = Socket(key="color", kind=bpy.types.NodeSocketColor, description="Scene-linear shaft tint and strength", default_value=(1.0, 1.0, 1.0, 1.0))

# --- [FLARE]

RADIUS: Final = Socket(key="radius", kind=bpy.types.NodeSocketFloat, description="Source disc radius over greater frame side", min_value=0.0, default_value=0.01)
EDGE: Final = Socket(key="softness", kind=bpy.types.NodeSocketFloat, description="Edge ramp past one pixel over greater frame side", min_value=0.0, default_value=0.01)
STREAK_LENGTH: Final = Socket(key="length", kind=bpy.types.NodeSocketFloat, description="Streak reach over greater frame side", min_value=0.0, default_value=0.25)
STREAK_DENSITY: Final = Socket(key="density", kind=bpy.types.NodeSocketFloat, description="Noise cells around source", min_value=0.0, default_value=24.0)
SHARPNESS: Final = Socket(key="sharpness", kind=bpy.types.NodeSocketFloat, description="Exponent narrowing each streak", min_value=1.0, default_value=3.0)
BAR_LENGTH: Final = Socket(key="length", kind=bpy.types.NodeSocketFloat, description="Bar half length over greater frame side", min_value=0.0, default_value=0.6)
THICKNESS: Final = Socket(key="thickness", kind=bpy.types.NodeSocketFloat, description="Bar width over greater frame side", min_value=0.0, default_value=0.004)
SQUEEZE_ANGLE: Final = Socket(key="angle", kind=bpy.types.NodeSocketFloatAngle, description="Counterclockwise squeeze axis turn")
MAGNIFICATION: Final = Socket(key="magnification", kind=bpy.types.NodeSocketFloat, description="Ring offset from frame center over source offset", default_value=-0.4)
RING_RADIUS: Final = Socket(key="radius", kind=bpy.types.NodeSocketFloat, description="Ring radius over greater frame side", min_value=0.0, default_value=0.2)
RING_WIDTH: Final = Socket(key="width", kind=bpy.types.NodeSocketFloat, description="Ring width over greater frame side", min_value=0.0, default_value=0.02)
RING_EDGE: Final = Socket(key="softness", kind=bpy.types.NodeSocketFloat, description="Edge ramp past one pixel over greater frame side", min_value=0.0, default_value=0.02)
SQUEEZE: Final = Socket(key="squeeze", kind=bpy.types.NodeSocketFloat, description="Horizontal aperture image compression", min_value=0.0, default_value=1.0)
FRINGE: Final = Socket(key="fringe", kind=bpy.types.NodeSocketFloat, description="Channel radius shift, toward blue above zero", min_value=-1.0, max_value=1.0)
FIRST: Final = Socket(key="first", kind=bpy.types.NodeSocketFloat, description="First ghost magnification", default_value=0.6)
LAST: Final = Socket(key="last", kind=bpy.types.NodeSocketFloat, description="Last ghost magnification", default_value=-1.0)
GHOST_RADIUS: Final = Socket(key="radius", kind=bpy.types.NodeSocketFloat, description="Largest ghost radius over greater frame side", min_value=0.0, default_value=0.03)
VARIATION: Final = Socket(key="variation", kind=bpy.types.NodeSocketFloatFactor, description="Size and position jitter within slots", default_value=0.5)
GHOST_EDGE: Final = Socket(key="softness", kind=bpy.types.NodeSocketFloatFactor, description="Edge ramp over ghost radius", default_value=0.3)

# --- [MODELS] ---------------------------------------------------------------------------


class LightRays(CompositorRecord, frozen=True, kw_only=True):
    """Highlight shafts marched toward a source through gaps in nearer surfaces."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Adds highlight shafts marched toward the source through its depth gaps."""
        key = highlight(shell.color, shell.input(THRESHOLD), shell.input(SMOOTHNESS))
        position, front, occluded = located(shell)
        rays = glare(
            vector("SCALE", key, 1.0 - occluded),
            "Sun Beams",
            inputs={"Sun Position": shell.space.sampled(position), "Size": shell.input(LENGTH) * shell.space.greater / vector("LENGTH", dimensions(shell.color)), "Jitter": shell.input(JITTER)},
        )
        return Ok(mixed(1.0, shell.color, vector("SCALE", vector("MULTIPLY", rays, shell.input(COLOR)), front), blend="ADD"))

    @staticmethod
    @override
    def requested(layer: str) -> Outcome[PassRequest]:
        """Requests depth for source occlusion."""
        return Ok(PassRequest.depth(layer, precise=False))


class LensFlare(CompositorRecord, frozen=True, kw_only=True):
    """Source disc, radial streaks, anamorphic bar, halo, and ghosts generated as light, each section's emission and the streak basis holding their cases, the ghosts their iris, grading, and count."""

    hotspot_emission: Emission = Emission(spectrum=Tint(start=(1.0, 0.9, 0.8, 1.0), end=(1.0, 0.9, 0.8, 1.0)), intensity=3.0)
    starburst_emission: Emission = Emission(spectrum=Tint(start=(1.0, 0.9, 0.8, 1.0), end=(1.0, 0.9, 0.8, 1.0)), intensity=0.0)
    starburst_basis: Basis = Perlin(texture=Noise(noise_dimensions="4D", scale=1.0, roughness=0.563))
    anamorphic_emission: Emission = Emission(spectrum=Tint(start=(0.04, 0.34, 1.0, 1.0), end=(0.04, 0.34, 1.0, 1.0)), intensity=0.0)
    halo_emission: Emission = Emission(spectrum=Tint(start=(0.124, 0.009, 0.194, 1.0), end=(0.124, 0.009, 0.194, 1.0)), intensity=0.0)
    ghosts_emission: Emission = Emission(
        spectrum=Gradient(ramp=Ramp(stops=(Stop(position=0.0, color=(0.12, 0.02, 0.2)), Stop(position=0.5, color=(0.02, 0.1, 0.08)), Stop(position=1.0, color=(0.2, 0.08, 0.02))))), intensity=0.0
    )
    iris: Annotated[Aperture, msgspec.Meta(description="Ghost outline")] = Aperture()
    grading: Annotated[Grading, msgspec.Meta(description="Ghost color per aperture image or along axis")] = Grading.INSTANCE
    count: Annotated[int, msgspec.Meta(ge=1, description="Aperture images along source axis")] = 5

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Adds the source-centered flare sections to the stage input under finite-disc visibility."""
        read, frame = shell.input, shell.space
        center = frame.extent * 0.5
        seed = read(SEED)

        def ramped(distance: Expr, length: Scalar) -> tuple[Expr, Expr]:
            remaining = math("MAXIMUM", math("SUBTRACT", length, distance), 0.0) / length
            return math("MINIMUM", distance / length, 1.0), remaining * remaining

        position, front, occluded = located(shell)
        source = position * frame.extent
        axis, offset = source - center, frame.point - source
        rho, pixel, radius = vector("LENGTH", offset), 1.0 / frame.greater, read(RADIUS)
        edge, diameter = rho - radius, Some(radius * 2.0)
        disc = coverage(edge, diameter, 0.0, pixel)
        hidden, shown = (Expr(kind=bpy.types.CompositorNodeLevels, inputs=(("Image", image), ("Channel", "Red")), socket="Mean") for image in (disc * occluded, disc))
        visible = front * (1.0 - hidden / shown)
        time = clocked(read, STARBURST.panel(CLOCK.key))
        spoke = vector("SCALE", vector("NORMALIZE", offset), read(STARBURST, STREAK_DENSITY) / tau)
        ((streak, _),) = textured(shell, STARBURST.panel(STREAKS), self.starburst_basis, spoke, time, seed, streams=(stream(LensFlare.starburst_basis),))
        disc_tone, _ = ramped(rho, radius)
        star_tone, star_falloff = ramped(rho, read(STARBURST, STREAK_LENGTH))
        turned = rotated(offset, read(ANAMORPHIC, SQUEEZE_ANGLE), inverted=True)
        bar_tone, bar_falloff = ramped(abs(turned["X"]), read(ANAMORPHIC, BAR_LENGTH))
        delta = vector("LENGTH", frame.point - vector("MULTIPLY_ADD", axis, read(HALO, MAGNIFICATION), center)) - read(HALO, RING_RADIUS)
        width, thickness = read(HALO, RING_WIDTH), read(ANAMORPHIC, THICKNESS)
        sections = (
            (HOTSPOT, self.hotspot_emission, coverage(edge, diameter, read(HOTSPOT, EDGE), pixel), disc_tone),
            (STARBURST, self.starburst_emission, math("MAXIMUM", math("MULTIPLY_ADD", streak, 2.0, -1.0), 0.0) ** read(STARBURST, SHARPNESS) * star_falloff, star_tone),
            (ANAMORPHIC, self.anamorphic_emission, coverage(math("MULTIPLY_ADD", thickness, -0.5, abs(turned["Y"])), Some(thickness), 0.0, pixel) * bar_falloff, bar_tone),
            (HALO, self.halo_emission, coverage(math("MULTIPLY_ADD", width, -0.5, abs(delta)), Some(width), read(HALO, RING_EDGE), pixel), math("ADD", delta / width, 0.5, clamp=True)),
        )
        first, last, variation = read(GHOSTS, FIRST), read(GHOSTS, LAST), read(GHOSTS, VARIATION)
        along = vector("DOT_PRODUCT", frame.point - center, axis) / vector("DOT_PRODUCT", axis, axis)
        graded = math("DIVIDE", along - first, last - first, clamp=True)
        reflections = GHOSTS.title

        def reflected(evaluate: Callable[[tuple[Scalar, *tuple[Scalar, ...]]], tuple[Expr, ...]], index: Expr, state: Mapping[str, Expr]) -> Mapping[str, Term]:
            drawn = hashed(seed, float(stream(LensFlare.ghosts_emission)), instance=index)
            shrink = 1.0 - variation * drawn["X"]
            slot = math("MULTIPLY_ADD", drawn["Y"] - 0.5, variation, index + 0.5) / self.count
            magnification = mixed(slot, first, last)
            flipped = vector("SCALE", frame.point - vector("MULTIPLY_ADD", axis, magnification, center), math("MULTIPLY_ADD", magnification < 0.0, -2.0, 1.0))
            point = xyz(flipped["X"] * read(GHOSTS, SQUEEZE), -flipped["Y"])
            bearing, reach = math("ARCTAN2", point["Y"], point["X"]), vector("LENGTH", point)
            outer, inner = self.iris.radial(bearing, EXPRESSIONS), self.iris.radial(bearing, EXPRESSIONS, self.iris.obstruction)
            size = read(GHOSTS, GHOST_RADIUS) * shrink
            ramp = read(GHOSTS, GHOST_EDGE) * size + pixel

            def channel(factor: Expr) -> Expr:
                extent = size * factor
                kept = math("SUBTRACT", 0.5, (reach - extent * outer) / ramp, clamp=True)
                held = math("MINIMUM", kept, math("ADD", 1.0, (reach - extent * inner) / ramp, clamp=True)) if self.iris.obstruction > 0.0 else kept
                return switched(extent > 0.0, 0.0, held)

            channels = xyz(*map(channel, fringed(read(GHOSTS, FRINGE), EXPRESSIONS)))
            mask = vector("SCALE", channels, 1.0 / (shrink * shrink)) if self.iris.obstruction < 1.0 else xyz()
            light = evaluate((slot if self.grading is Grading.INSTANCE else graded,))[0]
            return {reflections: state[reflections] + vector("MULTIPLY", mask, light)}

        def lit(panel: InterfacePanel, light: Emission, weight: Expr, tone: Expr) -> Outcome[Expr]:
            return emitted(shell, panel.panel(LIGHT), light, (tone,)).map(lambda colors: switched(read(panel), (0.0, 0.0, 0.0), vector("SCALE", colors[0], weight)))

        def summed(section_lights: tuple[Expr, ...], ghost_lights: Expr) -> Expr:
            first, *rest = section_lights
            total = sum(rest, first) + switched(read(GHOSTS), (0.0, 0.0, 0.0), ghost_lights)
            return mixed(1.0, shell.color, vector("SCALE", total, visible), blend="ADD")

        carry = ((reflections, bpy.types.NodeSocketVector, (0.0, 0.0, 0.0)),)
        ghosts = emitter(shell, GHOSTS.panel(LIGHT), self.ghosts_emission).map(lambda evaluate: repeat_zone(self.count, carry, partial(reflected, evaluate), key=Some(GHOSTS.key))[reflections])
        return combined(summed, accumulated(starmap(lit, sections)), ghosts)

    requested = staticmethod(depth_precise)


# --- [INTERFACES] -----------------------------------------------------------------------

DEFAULTS: Final = LensFlare()
HOTSPOT: Final = InterfacePanel.of(
    "hotspot", Interface(inputs=(EDGE,), panels=(emission(LIGHT, DEFAULTS.hotspot_emission, "Light from disc center to rim"),)), description="Source disc", toggle=Some(True)
)
STARBURST: Final = InterfacePanel.of(
    "starburst",
    Interface(
        inputs=(STREAK_LENGTH, STREAK_DENSITY, SHARPNESS),
        panels=(
            emission(LIGHT, DEFAULTS.starburst_emission, "Light from streak root to tip"),
            bases(STREAKS, DEFAULTS.starburst_basis, "Texture forming streaks"),
            InterfacePanel.of(CLOCK.key, Clock(speed=0.0)),
        ),
    ),
    description="Radial streaks about source",
    toggle=Some(True),
)
ANAMORPHIC: Final = InterfacePanel.of(
    "anamorphic",
    Interface(inputs=(BAR_LENGTH, THICKNESS, SQUEEZE_ANGLE), panels=(emission(LIGHT, DEFAULTS.anamorphic_emission, "Light from bar center to ends"),)),
    name="Anamorphic Bar",
    description="Line through source along squeeze axis",
    toggle=Some(False),
)
HALO: Final = InterfacePanel.of(
    "halo",
    Interface(inputs=(MAGNIFICATION, RING_RADIUS, RING_WIDTH, RING_EDGE), panels=(emission(LIGHT, DEFAULTS.halo_emission, "Light from inner to outer ring edge"),)),
    description="Ring centered along source axis",
    toggle=Some(True),
)
GHOSTS: Final = InterfacePanel.of(
    "ghosts",
    Interface(inputs=(SQUEEZE, FRINGE, FIRST, LAST, GHOST_RADIUS, VARIATION, GHOST_EDGE), panels=(emission(LIGHT, DEFAULTS.ghosts_emission, "Light from first ghost to last"),)),
    description="Aperture images along source axis",
    toggle=Some(True),
)

# --- [OPERATIONS] -----------------------------------------------------------------------


def located(shell: GraphInputs) -> tuple[Expr, Expr, Expr]:
    """Returns the source's frame fractions, its ahead gate, and its depth-pass occlusion, zero unless a bound object occludes."""
    direction = shell.menu(SOURCE, READING, cases={MenuItem.of(Reading.POSITION): False, MenuItem.of(Reading.DIRECTION): True})
    bound = shell.menu(SOURCE, KIND, cases={MenuItem.of(Kind.FRAME_POSITION): False, MenuItem.of(Kind.OBJECT): True})
    sighted = Sighted.of(shell.input(SOURCE, BOUND), direction)
    return (switched(bound, shell.input(SOURCE, POSITION), sighted.position), switched(bound, 1.0, sighted.ahead), (shell.layer("Depth") < sighted.depth) * shell.input(SOURCE, OCCLUSION) * bound)


def source_checked(identity: Identity, scene: bpy.types.Scene, entry: Option[bpy.types.SceneCompositorEffect]) -> Outcome[None]:
    """Refuses a bound object source without an object or under a camera that cannot project it."""

    def bound(held: bpy.types.SceneCompositorEffect, kind: Kind, reading: Reading) -> Outcome[None]:
        match kind:
            case Kind.FRAME_POSITION:
                return Ok(None)
            case Kind.OBJECT:
                return paired(
                    entry_input(identity, held, SOURCE, BOUND).bind(
                        lambda socket: Descriptor.resolve(socket, ("value",), bpy.types.PointerProperty).bind(lambda descriptor: Present(descriptor=descriptor).check(bpy.context, Some(socket)))
                    ),
                    camera_type(*(("PERSP",) if reading is Reading.DIRECTION else ("PERSP", "ORTHO"))).check(bpy.context, Some(scene)),
                ).map(lambda _: None)

    def read(held: bpy.types.SceneCompositorEffect) -> Outcome[None]:
        return captured(identity, held).map(valued).bind(lambda values: paired(chosen(values, Kind, SOURCE, KIND), chosen(values, Reading, SOURCE, READING))).bind(lambda pair: bound(held, *pair))

    return entry.map(read).default_value(Ok(None))


# --- [COMPOSITION] ----------------------------------------------------------------------

light_rays: Final = CompositorEffect(
    LightRays,
    interface=Interface(inputs=(THRESHOLD, SMOOTHNESS, LENGTH, JITTER, COLOR), panels=(SOURCE,)),
    synonyms=("light rays", "god rays", "sun beams", "sunbeams", "light shafts", "crepuscular rays", "volumetric light"),
    main=path_key(LENGTH),
    usual=(0.2, 0.8),
    check=Some(source_checked),
)
lens_flare: Final = CompositorEffect(
    LensFlare,
    interface=Interface(inputs=(RADIUS, SEED), panels=(SOURCE, HOTSPOT, STARBURST, ANAMORPHIC, HALO, GHOSTS)),
    synonyms=("lens flare", "flare", "starburst", "halo", "ghosts", "anamorphic", "streak", "sun flare"),
    main=path_key(RADIUS),
    usual=(0.005, 0.03),
    check=Some(source_checked),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Grading", "lens_flare", "light_rays"]
