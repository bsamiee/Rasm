"""Light scattered inside a lens: bloom, veiling glare, streaks, aperture diffraction and ghosts."""

from functools import partial
from math import cos, hypot, pi, sin, tau
from typing import Annotated, ClassVar, Final, override

import bpy
from expression import NOTHING, Ok, Option, option, Some
from mathutils import Matrix
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
from rasm.nodes.expressions.conditions import switch, where
from rasm.nodes.expressions.values import combine_xyz, Component, Expr, Input, math, mix, vector_math
from rasm.nodes.expressions.zones import repeat_zone
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.settings.images import image_texture
from rasm.nodes.settings.ramps import ColorRamp, ColorStop
import scipy

from rasm.addons.addon import Addon
from rasm.addons.operators.gestures import Travel
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.inputs import entered, entry_value
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import CompositorRecord, Prepared, Stage, StagedEffect
from rasm.compositing.operations import filters
from rasm.compositing.operations.coordinates import dimensions, uv_mapped
from rasm.compositing.operations.filters import convolved, highlight
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.conditions import Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import context_member, rna_definition
from rasm.editors.image_editor.viewers import image_rect
from rasm.editors.interface.gizmos import Drag, Gizmo, GizmoGroup, GizmoShape
from rasm.editors.rectangles import Rect
from rasm.image_data.color.management import working_space
from rasm.image_data.generated import GeneratedImage
from rasm.image_data.settings import ImageSettings
from rasm.nodes.interfaces.sockets import Fixed, PanelToggle, Socket
from rasm.rasters.camera.apertures import Pupil
from rasm.rasters.frames import Raster
from rasm.rasters.sampling.noise import Specks
from rasm.records.faults import Outcome, typed
from rasm.records.fields import NonNegative, Unit
from rasm.records.hashes import content_hash

from ..operations.filters import bloomed, Highlights, iris_convolved, streaked
from ..operations.optics import Iris

# --- [VALUES] ---------------------------------------------------------------------------

KERNELS: Final = Ownership(kind=bpy.types.Image, key="pupil_kernel", persistence=Persistence.USED)
DIRT_FIELDS: Final = Ownership(kind=bpy.types.Image, key="lens_dirt", persistence=Persistence.USED)
RING_SEGMENTS: Final = 64
RING_VERTICES: Final = tuple((cos(tau * step / RING_SEGMENTS), sin(tau * step / RING_SEGMENTS)) for step in range(RING_SEGMENTS + 1))
ACTIVE_NODE_GIZMO: Final = Equals(descriptor=Descriptor(root=bpy.types.SpaceImageEditor, prop=rna_definition(bpy.types.SpaceImageEditor).properties["show_gizmo_active_node"]), accepted=(True,))

# --- [TYPES] ----------------------------------------------------------------------------

# --- [BLOOM]


class BloomHighlights(Highlights, frozen=True, kw_only=True):
    """Bloom from bright parts alone, in place of the whole picture."""

    use: PanelToggle = False


class LensDirt(msgspec.Struct, frozen=True, kw_only=True):
    """Dirt on the front element, lit by the bloom."""

    use: PanelToggle = False
    strength: Annotated[Input[float], msgspec.Meta(ge=0.0, le=5.0, description="Light on the dirt as a multiple of the bloom")] = 1.0
    specks: Annotated[Specks, Fixed, msgspec.Meta(description="Size, coverage and pattern of the dirt")] = Specks()


class Bloom(CompositorRecord, frozen=True, kw_only=True):
    """Soft glow around light, spread from the picture without adding to its light."""

    scatter: Annotated[Input[Unit], msgspec.Meta(description="Share of the light that spreads, as measured in a frame 1920 pixels wide", extra={"usual": (0.0, 0.25)})] = 0.04
    size: Annotated[Input[Unit], msgspec.Meta(description="Reach of the glow over greater frame side")] = 0.28125
    tint: Annotated[Input[tuple[float, float, float, float]], bpy.types.NodeSocketColor, msgspec.Meta(description="Scene-linear color multiplying the glow")] = (1.0, 1.0, 1.0, 1.0)
    highlights: BloomHighlights = BloomHighlights()
    lens_dirt: LensDirt = LensDirt()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Moves a share of the light from where it falls to the average of its blurred copies.

        Returns:
            The same glow in a preview, a final frame and a print. A larger picture averages in more small blurs, so the share grows with their number.
        """
        frame, color, dirt = inputs.space, inputs.color, self.lens_dirt
        octaves, reference = (math("LOGARITHM", math("MAXIMUM", width, 2.0), 2.0) for width in (frame.pixels(self.size), math("MULTIPLY", self.size, 1920.0)))
        share = math("DIVIDE", math("MULTIPLY", self.scatter, octaves), reference, clamp=True)
        light = switch(self.highlights.use, color, highlight(color, self.highlights.threshold, self.highlights.smoothness))
        glow = vector_math("MULTIPLY", bloomed(light, frame.pixels(self.size)), self.tint)
        clean = vector_math("SCALE", glow, share) + vector_math("MULTIPLY_ADD", light, -share, color)

        def dirtied(camera: Raster) -> Expr:
            field = GeneratedImage(
                ownership=DIRT_FIELDS,
                content=content_hash(Specks, dirt.specks, camera.shape, providers=(numpy,)),
                name="Lens Dirt",
                pixels=lambda: Ok(Some(numpy.broadcast_to((coverage := dirt.specks.field(camera.shape))[..., None], (*coverage.shape, 3)))),
                settings=ImageSettings(colorspace=PyOpenColorIO.ROLE_DATA),
            )
            covered = uv_mapped(image_texture(field), combine_xyz(frame.fraction["X"], frame.fraction["Y"], 1.0))
            return switch(dirt.use, clean, clean + vector_math("SCALE", vector_math("MULTIPLY", glow, covered), share * dirt.strength))

        return inputs.camera().map(dirtied)


# --- [LENS]


class Veil(msgspec.Struct, frozen=True, kw_only=True):
    """Light scattered inside the eye or lens, after Spencer and others."""

    use: PanelToggle = True
    view_angle: Annotated[Input[float], msgspec.Meta(ge=pi / 18.0, le=pi, description="Angle the frame spans for its viewer. A narrower one spreads the glare further", extra={"unit": "rad"})] = (
        pi / 4.0
    )


class Glare(StagedEffect, frozen=True, kw_only=True):
    """Haze of light over the whole picture, with the spectral diffraction of an iris when asked for."""

    prepared_when: ClassVar[Socket | None] = Socket(key="diffraction", kind=bpy.types.NodeSocketBool)
    veil: Veil = Veil()
    diffraction: Annotated[Input[bool], msgspec.Meta(description="Diffract the whole picture through the iris")] = False
    pupil: Annotated[Pupil, Fixed, msgspec.Meta(description="Iris that diffracts")] = Pupil()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Scatters the picture through the Fog Glow kernel, which spans an angle over the greater side of the stored picture."""
        sides = dimensions(inputs.color)
        spanned = math("MULTIPLY", self.veil.view_angle, math("MAXIMUM", sides["X"], sides["Y"]) / inputs.space.greater)
        size = math("DIVIDE", pi - spanned, pi * 17.0 / 18.0, clamp=True) ** 3.0
        veiled = switch(self.veil.use, inputs.color, filters.glare(inputs.color, "Fog Glow", inputs={"Size": size}))
        return Ok(inputs.rasters.map(lambda rasters: switch(self.diffraction, veiled, convolved(veiled, pupil_kernel(self.pupil, inputs.config, rasters)))).default_value(veiled))

    @override
    def prepare(self, stage: Stage, /) -> Outcome[Option[Prepared]]:
        """Fixes the pixel geometry the diffraction kernel is computed for."""
        return Ok(Some(stage.rasters))


class ApertureDiffraction(StagedEffect, frozen=True, kw_only=True):
    """Stars that the blades of an iris draw around bright points, computed over the visible spectrum."""

    strength: Annotated[Input[NonNegative], msgspec.Meta(description="Light of the stars as a multiple of the highlights", extra={"usual": (0.0, 2.0)})] = 1.0
    recovery: Annotated[Input[NonNegative], msgspec.Meta(description="Stops clipped highlights regain before they spread")] = 0.0
    highlights: Highlights = Highlights(threshold=1.0, smoothness=0.25)
    pupil: Annotated[Pupil, Fixed, msgspec.Meta(description="Iris that diffracts")] = Pupil()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Adds the highlights convolved with the diffraction pattern."""

        def starred(rasters: tuple[Raster, Raster]) -> Expr:
            controls = {
                "Highlights Threshold": self.highlights.threshold,
                "Highlights Smoothness": self.highlights.smoothness,
                "Strength": self.strength * math("POWER", 2.0, self.recovery),
                "Kernel Data Type": "Color",
                "Color Kernel": image_texture(pupil_kernel(self.pupil, inputs.config, rasters)),
            }
            return mix(1.0, inputs.color, filters.glare(inputs.color, "Kernel", inputs=controls), blend="ADD")

        return Ok(inputs.rasters.map(starred).default_value(inputs.color))

    @override
    def prepare(self, stage: Stage, /) -> Outcome[Option[Prepared]]:
        """Fixes the pixel geometry the diffraction kernel is computed for."""
        return Ok(Some(stage.rasters))


class Streaks(CompositorRecord, frozen=True, kw_only=True):
    """Lines of light through bright points: one across an anamorphic lens, several through a star filter."""

    strength: Annotated[Input[NonNegative], msgspec.Meta(description="Light of the streaks as a multiple of the highlights", extra={"usual": (0.0, 4.0)})] = 1.0
    lines: Annotated[Input[int], msgspec.Meta(ge=1, description="Lines through each point, each with two arms", extra={"usual": (1, 4)})] = 1
    length: Annotated[Input[Unit], msgspec.Meta(description="Reach of each arm over greater frame side", extra={"usual": (0.05, 0.8)})] = 0.4
    angle: Annotated[Input[float], msgspec.Meta(description="Counterclockwise turn of the first line from horizontal", extra={"unit": "rad"})] = 0.0
    color: Annotated[Input[tuple[float, float, float, float]], bpy.types.NodeSocketColor, msgspec.Meta(description="Scene-linear color multiplying the streaks")] = (0.25, 0.5, 1.0, 1.0)
    highlights: Highlights = Highlights(threshold=1.0, smoothness=0.25)

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Adds the highlights smeared along each line, the lines spread evenly over half a turn."""
        light = highlight(inputs.color, self.highlights.threshold, self.highlights.smoothness)
        length = inputs.space.pixels(self.length)

        def lined(index: Expr, held: Expr) -> Expr:
            return held + streaked(light, length, math("ADD", self.angle, index * pi / self.lines))

        spread = repeat_zone(self.lines, combine_xyz(), lined, key=Some("lines"))
        return Ok(mix(1.0, inputs.color, vector_math("SCALE", vector_math("MULTIPLY", spread, self.color), self.strength), blend="ADD"))


class Ghosts(CompositorRecord, frozen=True, kw_only=True):
    """Out-of-focus images of bright points, reflected between the elements of a lens and strung through the frame center."""

    strength: Annotated[Input[NonNegative], msgspec.Meta(description="Light of each ghost as a multiple of the highlights", extra={"usual": (0.0, 1.0)})] = 0.2
    count: Annotated[Input[int], msgspec.Meta(ge=1, description="Reflections, each an image of every bright point", extra={"usual": (2, 12)})] = 6
    first: Annotated[Input[float], msgspec.Meta(description="Magnification of the first ghost, below zero across the frame center")] = 0.6
    last: Annotated[Input[float], msgspec.Meta(description="Magnification of the last ghost")] = -1.5
    size: Annotated[Input[NonNegative], msgspec.Meta(description="Radius of a ghost at magnification 1, over greater frame side", extra={"usual": (0.002, 0.05)})] = 0.015
    dispersion: Annotated[Input[Unit], msgspec.Meta(description="Difference in magnification between red and blue")] = 0.02
    coating: Annotated[ColorRamp, msgspec.Meta(description="Color the lens coatings give each ghost, from first to last")] = ColorRamp(
        stops=(ColorStop(position=0.0, color=(0.55, 0.35, 1.0)), ColorStop(position=0.5, color=(0.3, 1.0, 0.75)), ColorStop(position=1.0, color=(1.0, 0.6, 0.3)))
    )
    iris: Iris = Iris()
    highlights: Highlights = Highlights(threshold=1.0, smoothness=0.25)

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Images the highlights through the iris, then lays that picture over the frame at each magnification.

        Returns:
            The picture with its ghosts, each fading as its source nears the corner, so none disappears at once when a light leaves the frame.
        """
        frame = inputs.space
        spots = iris_convolved(highlight(inputs.color, self.highlights.threshold, self.highlights.smoothness), self.iris.image(), frame.pixels(self.size))
        offset, corner = frame.point - frame.extent * 0.5, vector_math("LENGTH", frame.extent) * 0.5

        def reflected(index: Expr, held: Expr) -> Expr:
            position = math("DIVIDE", index + 0.5, self.count)
            magnification = mix(position, self.first, self.last)

            def channel(name: Component, shift: float) -> Expr:
                source = offset / math("MULTIPLY", magnification, math("MULTIPLY_ADD", self.dispersion, shift, 1.0))
                fade = math("SUBTRACT", 1.0, (vector_math("LENGTH", source) / corner) ** 2.0, clamp=True)
                return uv_mapped(spots, frame.sampled((source + frame.extent * 0.5) / frame.extent))[name] * fade

            light = combine_xyz(channel("Red", -0.5), channel("Green", 0.0), channel("Blue", 0.5))
            return held + where(abs(magnification) > 1e-3, vector_math("MULTIPLY", light, self.coating.node(position)), (0.0, 0.0, 0.0))

        ghosts = repeat_zone(self.count, combine_xyz(), reflected, key=Some("ghosts"))
        return Ok(mix(1.0, inputs.color, vector_math("SCALE", ghosts, self.strength), blend="ADD"))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [KERNELS]


def pupil_kernel(pupil: Pupil, config: PyOpenColorIO.Config, rasters: tuple[Raster, Raster]) -> GeneratedImage:
    """Diffraction pattern of a pupil in the file's working RGB space, one image shared by the effects that ask for it."""
    data, camera = rasters
    working = working_space()
    content = content_hash(Pupil, pupil, config.getCacheID(), working, rasters, providers=(numpy, scipy, PyOpenColorIO))

    def plane() -> Outcome[Option[NDArray[numpy.float32]]]:
        return pupil.kernel(config, data, camera=camera, working=working)

    return GeneratedImage(ownership=KERNELS, content=content, name="Spectral Pupil", pixels=plane, settings=ImageSettings(colorspace=PyOpenColorIO.ROLE_DATA))


# --- [GIZMO]


def read_bloom_ring(addon: Addon, context: bpy.types.Context) -> Outcome[Option[tuple[bpy.types.Scene, bpy.types.SceneCompositorEffect, float, Rect]]]:
    """Reads the active Bloom entry's size and the displayed Image Editor frame rectangle."""
    match context_member(context, bpy.types.Scene).to_option(), context_member(context, bpy.types.Region).to_option():
        case Some(scene), Some(region) if (frame := image_rect(region)).width > 0.0 and frame.height > 0.0:
            return (
                option
                .of_optional(scene.compositor_effects.active)
                .bind(lambda active: bloom.named(addon, scene, active.name).to_option())
                .map(lambda entry: entry_value(addon, entry, item_key(Bloom.size)).bind(partial(typed, float, Bloom.size)).map(lambda size: Some((scene, entry, size, frame))))
                .default_value(Ok(NOTHING))
            )
        case _:
            return Ok(NOTHING)


def place_bloom_ring(state: tuple[bpy.types.Scene, bpy.types.SceneCompositorEffect, float, Rect]) -> Outcome[Option[Matrix]]:
    """Centers and scales the unit circle onto the active Bloom radius in region pixels."""
    _, _, size, frame = state
    radius = max(size * max(frame.width, frame.height), 4.0)
    return Ok(Some(Matrix.Translation((*frame.center, 0.0)) @ Matrix.Diagonal((radius, radius, 1.0, 1.0))))


def drag_bloom_ring(addon: Addon, _gizmo: bpy.types.Gizmo, context: bpy.types.Context) -> Outcome[Option[Drag]]:
    """Captures the Bloom entry and maps radial travel from the press to its size."""

    def bound(scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, initial: float, frame: Rect) -> Drag:
        center_x, center_y = frame.center
        extent = max(frame.width, frame.height)
        owner, name, address = IdReference.of(scene), entry.name, entry.as_pointer()

        def write(value: float) -> Outcome[None]:
            return (
                owner
                .resolve()
                .bind(lambda live: bloom.named(addon, live, name))
                .to_option()
                .filter(lambda live: live.as_pointer() == address)
                .map(lambda live: entered(addon, live, {item_key(Bloom.size): value}).map(lambda _: None))
                .default_value(Ok(None))
            )

        def move(travel: Travel) -> Outcome[None]:
            x, y = travel.x - center_x, travel.y - center_y
            delta = (hypot(x, y) - hypot(x - travel.dx, y - travel.dy)) / extent
            value = initial + delta * (0.1 if travel.precise else 1.0)
            return write(min(max(round(value * 20.0) / 20.0 if travel.snapped else value, 0.0), 1.0))

        return Drag(move=move, cancel=lambda: write(initial))

    return read_bloom_ring(addon, context).map(lambda snapshot: snapshot.starmap(bound))


# --- [COMPOSITION] ----------------------------------------------------------------------

BLOOM_RING: Final = GizmoGroup(
    key="bloom_ring",
    space="IMAGE_EDITOR",
    gizmos=(
        Gizmo(
            kind=GizmoShape(key="bloom_ring", primitive="LINE_STRIP", vertices=RING_VERTICES, drag=drag_bloom_ring),
            matrix=place_bloom_ring,
            properties={"use_draw_scale": False, "use_draw_modal": True},
        ),
    ),
    read=read_bloom_ring,
    condition=ACTIVE_NODE_GIZMO,
)
bloom: Final = CompositorEffect(Bloom, synonyms=("glow", "glare", "soft light", "diffusion", "pro-mist", "lens dirt"), registers=(DIRT_FIELDS, BLOOM_RING))
glare: Final = CompositorEffect(Glare, synonyms=("glare", "veiling", "fog glow", "scatter", "wash", "haze", "diffraction"), registers=(KERNELS,))
aperture_diffraction: Final = CompositorEffect(ApertureDiffraction, synonyms=("starburst", "sunstar", "star glare", "diffraction spikes", "iris", "glare"), registers=(KERNELS,))
streaks: Final = CompositorEffect(Streaks, synonyms=("anamorphic", "star filter", "cross screen", "starlight", "flare", "glint", "sparkle"))
ghosts: Final = CompositorEffect(Ghosts, synonyms=("lens ghosts", "reflections", "flare", "internal reflection"))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ApertureDiffraction", "Bloom", "Ghosts", "Glare", "Streaks", "aperture_diffraction", "bloom", "ghosts", "glare", "streaks"]
