"""Whole-frame scatter of scene light: bloom lighting lens dirt with an Image Editor radius ring, veiling glare and starburst diffraction through native FFT kernels, highlight ghosts, and film halation."""

from collections.abc import Callable
from functools import partial
from math import cos, hypot, sin, tau
from typing import Annotated, ClassVar, Final, override

import bpy
from expression import NOTHING, Ok, Option, option, Some
from mathutils import Matrix
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import scipy

from rasm.blender.commands.modal import Travel
from rasm.blender.data.ids.images import Tag
from rasm.blender.data.ids.ownership import Ownership, Saved
from rasm.blender.data.lifecycle.identity import Identity, Key
from rasm.blender.data.lifecycle.registration import Acquisitions
from rasm.blender.data.rna.conditions import Setting
from rasm.blender.data.rna.descriptors import Descriptor
from rasm.blender.data.rna.paths import rna_definition, root_in
from rasm.blender.nodes.images import Generated
from rasm.blender.nodes.interface import Interface, InterfacePanel, Socket
from rasm.blender.nodes.stock import StockInput
from rasm.blender.nodes.terms import Expr, math, mixed, Scalar, switched, vector, xyz
from rasm.blender.render.compositor import filters
from rasm.blender.render.compositor.coordinates import dimensions, shorter, uv_mapped
from rasm.blender.render.compositor.effects import CompositorEffect, CompositorRecord, Prepared, Stage
from rasm.blender.render.compositor.filters import blurred, convolved, highlight, HIGHLIGHTS
from rasm.blender.render.compositor.inputs import entered, entry_value, GraphInputs, path_key
from rasm.blender.ui.drawing.canvas import Rect
from rasm.blender.ui.elements.gizmos import Drag, Gizmo, GizmoGroup, Shape
from rasm.blender.ui.images.views import framed
from rasm.imaging.geometry.frames import Raster
from rasm.imaging.sampling.tiles import Pupil, Specks
from rasm.records.faults import Outcome, typed
from rasm.records.stores import content_hash

# --- [CONSTANTS] ------------------------------------------------------------------------

KERNELS: Final = Ownership(kind=bpy.types.Image, key="pupil_kernel", saved=Saved.USED)
STAR_KERNELS: Final = Ownership(kind=bpy.types.Image, key="star_pupil_kernel", saved=Saved.USED)
DIRT_FIELDS: Final = Ownership(kind=bpy.types.Image, key="lens_dirt", saved=Saved.USED)
THRESHOLD, SMOOTHNESS = HIGHLIGHTS.inputs
SCATTER: Final = Socket(key="scatter", kind=bpy.types.NodeSocketFloatFactor, description="Share of scene light spread into bloom", default_value=0.7 * 0.15**1.5)
SIZE: Final = Socket(key="size", kind=bpy.types.NodeSocketFloatFactor, description="Widest bloom level over greater frame side", default_value=0.28125)
DIRT_STRENGTH: Final = Socket(key="strength", kind=bpy.types.NodeSocketFloat, description="Dirt light multiple of bloom", min_value=0.0, max_value=5.0, default_value=1.0)
LENS_DIRT: Final = InterfacePanel.of("lens_dirt", Interface(inputs=(DIRT_STRENGTH,)), description="Bloom-lit front-element dirt", toggle=Some(False))
APERTURE: Final = Socket(key="aperture", kind=bpy.types.NodeSocketBool, description="Iris spectral diffraction")
VEIL_SIZE: Final = Socket(key="size", kind=bpy.types.NodeSocketFloatFactor, description="Spread over greater frame side, from a frame spanning 180 to 10 degrees", default_value=0.5)
VEIL: Final = InterfacePanel.of("veil", Interface(inputs=(VEIL_SIZE,)), description="Spencer photopic veiling glare", toggle=Some(True))
STAR_STRENGTH: Final = Socket(key="strength", kind=bpy.types.NodeSocketFloat, description="Diffraction star multiple of highlights", min_value=0.0, default_value=1.0)
STAR_RECOVERY: Final = Socket(key="recovery", kind=bpy.types.NodeSocketFloat, description="Stops clipped highlights regain before spreading", min_value=0.0, default_value=0.0)
STAR_HIGHLIGHTS: Final = InterfacePanel.of("highlights", HIGHLIGHTS.defaulted({THRESHOLD.key: 1.0, SMOOTHNESS.key: 0.25}), description="Light forming diffraction stars")
STRENGTH: Final = Socket(key="strength", kind=bpy.types.NodeSocketFloat, description="Ghost light multiple of highlights", min_value=0.0, default_value=1.0)
GHOST_HIGHLIGHTS: Final = InterfacePanel.of("highlights", HIGHLIGHTS, description="Light forming ghosts")
RADIUS: Final = Socket(key="radius", kind=bpy.types.NodeSocketFloat, description="Halo blur radius over greater frame side", min_value=0.0, default_value=0.0067)
COLOR: Final = Socket(key="color", kind=bpy.types.NodeSocketColor, description="Film re-exposure per channel", default_value=(1.0, 0.1, 0.0, 1.0))
HALO_HIGHLIGHTS: Final = InterfacePanel.of("highlights", HIGHLIGHTS.defaulted({THRESHOLD.key: 2.0, SMOOTHNESS.key: 1.0}), description="Light reaching film base")
RING_SEGMENTS: Final = 64
RING_VERTICES: Final = tuple((cos(tau * step / RING_SEGMENTS), sin(tau * step / RING_SEGMENTS)) for step in range(RING_SEGMENTS + 1))
ACTIVE_NODE_GIZMO: Final = Setting(descriptor=Descriptor(root=bpy.types.SpaceImageEditor, prop=rna_definition(bpy.types.SpaceImageEditor).properties["show_gizmo_active_node"]), accepted=(True,))

# --- [MODELS] ---------------------------------------------------------------------------


class Bloom(CompositorRecord, frozen=True, kw_only=True):
    """Whole-frame scatter toward a mip-chain mean, lighting lens dirt."""

    specks: Annotated[Specks, msgspec.Meta(description="Lens dirt coverage")] = Specks()

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Scatters toward the mip mean and lights camera-space lens dirt from a coverage field generated at camera resolution."""

        def built(camera: Raster) -> Expr:
            content = content_hash(Specks, self.specks, camera.shape, providers=(numpy,))

            def plane() -> Outcome[Option[NDArray[numpy.float32]]]:
                return Ok(Some(numpy.broadcast_to((coverage := self.specks.field(camera.shape))[..., None], (*coverage.shape, 3))))

            field = Expr(
                kind=bpy.types.CompositorNodeImage,
                content=Some(Generated(ownership=DIRT_FIELDS, content=content, name="Lens Dirt", plane=plane, tag=Tag(space=Some(PyOpenColorIO.ROLE_DATA)))),
                socket="Image",
                socket_type=bpy.types.NodeSocketColor,
            ).keyed(DIRT_FIELDS.key)
            fraction = shell.space.fraction
            dirt = uv_mapped(field, xyz(fraction["X"], fraction["Y"], 1.0))
            mean = filters.glare(shell.color, "Bloom", inputs={"Size": spread(shell, shell.input(SIZE))})
            scatter = shell.input(SCATTER)
            clean = mixed(scatter, shell.color, mean)
            return switched(shell.input(LENS_DIRT), clean, vector("ADD", clean, vector("SCALE", vector("MULTIPLY", mean, dirt), scatter * shell.input(LENS_DIRT, DIRT_STRENGTH))))

        return shell.camera().map(built)


class BloomRingGizmoGroup(msgspec.Struct, frozen=True, kw_only=True):
    """Image Editor radius handle for the active Bloom entry."""

    key: Key = "bloom_ring"

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns the gizmo group binding one circular drag ring to the active Bloom entry."""
        ring = Shape(key=self.key, primitive="LINE_STRIP", vertices=RING_VERTICES, drag=Some(partial(drag_bloom_ring, identity)))
        handle = Gizmo(kind=ring, place=place_bloom_ring, properties={"use_draw_scale": False, "use_draw_modal": True})
        return (GizmoGroup(key=self.key, space="IMAGE_EDITOR", gizmos=(handle,), read=partial(read_bloom_ring, identity), condition=Some(ACTIVE_NODE_GIZMO)),)


class Glare(CompositorRecord, frozen=True, kw_only=True):
    """Whole-frame point spread from photopic veiling glare and 31-band aperture diffraction."""

    pupil: Annotated[Pupil, msgspec.Meta(description="Iris spectral diffraction")] = Pupil()
    prepared_when: ClassVar[Socket | None] = APERTURE

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Applies the photopic veil, then 31-band spectral diffraction through native FFT convolution over the evaluated data and camera rasters."""
        veil = switched(shell.input(VEIL), shell.color, filters.glare(shell.color, "Fog Glow", inputs={"Size": spread(shell, shell.input(VEIL, VEIL_SIZE))}))
        return Ok(
            shell.rasters.map(lambda rasters: switched(shell.input(APERTURE), veil, convolved(veil, pupil_kernel(KERNELS, "Spectral Pupil", self.pupil, shell.config, rasters)))).default_value(veil)
        )

    @property
    @override
    def prepared(self) -> Callable[[Stage], Outcome[Option[Prepared]]]:
        """Builds the pupil from the evaluated input geometry without rewriting its pixels."""
        return lambda stage: Ok(Some(stage.rasters))


class StarGlare(CompositorRecord, frozen=True, kw_only=True):
    """Highlight-gated 31-band spectral diffraction starbursts convolved by `CompositorNodeGlare`."""

    pupil: Annotated[Pupil, msgspec.Meta(description="Iris spectral diffraction")] = Pupil()

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Extracts bright highlights and convolves them with the 31-band iris diffraction kernel via `CompositorNodeGlare` (`Type` = `Kernel`)."""

        def built(rasters: tuple[Raster, Raster]) -> Expr:
            kernel = pupil_kernel(STAR_KERNELS, "Star Diffraction Kernel", self.pupil, shell.config, rasters)
            kernel_image = Expr(kind=bpy.types.CompositorNodeImage, content=Some(kernel), socket="Image", socket_type=bpy.types.NodeSocketColor).keyed(STAR_KERNELS.key)
            strength = shell.input(STAR_STRENGTH) * math("POWER", 2.0, shell.input(STAR_RECOVERY))
            stars = filters.glare(
                shell.color,
                "Kernel",
                inputs={
                    **{stock.input: shell.input(STAR_HIGHLIGHTS, socket) for socket in HIGHLIGHTS.inputs for stock in socket.stock.to_list()},
                    "Strength": strength,
                    "Kernel Data Type": "Color",
                    "Color Kernel": kernel_image,
                },
            ).keyed("star_glare")
            return mixed(1.0, shell.color, stars, blend="ADD")

        return Ok(shell.rasters.map(built).default_value(shell.color))

    @property
    @override
    def prepared(self) -> Callable[[Stage], Outcome[Option[Prepared]]]:
        """Builds the spectral diffraction pupil from the evaluated input geometry without rewriting its pixels."""
        return lambda stage: Ok(Some(stage.rasters))


class Ghosts(CompositorRecord, frozen=True, kw_only=True):
    """Internal-reflection highlight ghosts at signed scales through frame center."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Adds recursive highlight ghosts to scene light."""
        reflected = filters.glare(
            shell.color,
            "Ghosts",
            inputs={
                **{stock.input: shell.input(GHOST_HIGHLIGHTS, socket) for socket in HIGHLIGHTS.inputs for stock in socket.stock.to_list()},
                "Strength": shell.input(STRENGTH),
                **{stock.input: shell.input(socket) for socket in ghosts.interface.inputs for stock in socket.stock.to_list()},
            },
        ).keyed("ghosts")
        return Ok(mixed(1.0, shell.color, reflected, blend="ADD"))


class Halation(CompositorRecord, frozen=True, kw_only=True):
    """Red-weighted highlight re-exposure reflected by a film base."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Adds the Gaussian highlight halo under per-channel film response."""
        key = highlight(shell.color, shell.input(HALO_HIGHLIGHTS, THRESHOLD), shell.input(HALO_HIGHLIGHTS, SMOOTHNESS)).keyed("key")
        halo = blurred(key, shell.space.pixel_size(shell.input(RADIUS)))
        return Ok(mixed(1.0, shell.color, vector("MULTIPLY", halo, shell.input(COLOR)), blend="ADD"))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [KERNELS]


def spread(shell: GraphInputs, size: Scalar) -> Expr:
    """Glare node size of a spread over the greater frame side, which the node reads over the shorter side of the overscanned image."""
    return shell.space.pixels(size) / shorter(dimensions(shell.color))


def pupil_kernel(ownership: Ownership[bpy.types.Image], name: str, pupil: Pupil, config: PyOpenColorIO.Config, rasters: tuple[Raster, Raster]) -> Generated:
    """Packs the 31-band CIE-weighted spectral diffraction kernel of `pupil` over `(data, camera)` rasters."""
    data, camera = rasters
    content = content_hash(Pupil, pupil, config.getCacheID(), data, camera, providers=(numpy, scipy, PyOpenColorIO))
    return Generated(ownership=ownership, content=content, name=name, plane=partial(pupil.kernel, config, data, camera=camera), tag=Tag(space=Some(PyOpenColorIO.ROLE_DATA)))


# --- [GIZMO]


def active_bloom(identity: Identity, scene: bpy.types.Scene) -> Option[bpy.types.SceneCompositorEffect]:
    """Returns the active owned Bloom entry on `scene`, if one is active."""
    return option.of_optional(next((entry for entry in bloom.entries(identity, scene) if entry.is_active), None))


def read_bloom_ring(identity: Identity, context: bpy.types.Context) -> Outcome[Option[tuple[bpy.types.SceneCompositorEffect, float, Rect]]]:
    """Reads the active Bloom entry's size and the displayed Image Editor frame rectangle."""
    match root_in(bpy.types.Scene, context), root_in(bpy.types.Region, context):
        case Some(scene), Some(region):
            frame = framed(region)
            return (
                active_bloom(identity, scene)
                .map(lambda entry: entry_value(identity, entry, SIZE).bind(lambda raw: typed(float, SIZE.key, raw)).map(lambda size: Some((entry, size, frame))))
                .default_value(Ok(NOTHING))
                if frame.width > 0.0 and frame.height > 0.0
                else Ok(NOTHING)
            )
        case _:
            return Ok(NOTHING)


def place_bloom_ring(state: tuple[bpy.types.SceneCompositorEffect, float, Rect]) -> Outcome[Option[Matrix]]:
    """Centers and scales the unit circle onto the active Bloom radius in region pixels."""
    _, size, frame = state
    radius = max(size * max(frame.width, frame.height), 4.0)
    return Ok(Some(Matrix.Translation((*frame.center, 0.0)) @ Matrix.Diagonal((radius, radius, 1.0, 1.0))))


def drag_bloom_ring(identity: Identity, _gizmo: bpy.types.Gizmo, context: bpy.types.Context) -> Outcome[Option[Drag]]:
    """Captures the Bloom entry and maps radial travel from the press to its size."""

    def bound(scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, initial: float, frame: Rect) -> Drag:
        center_x, center_y = frame.center
        extent = max(frame.width, frame.height)

        def write(value: float) -> Outcome[None]:
            return (
                option
                .of_optional(next((live for live in bloom.entries(identity, scene) if live == entry), None))
                .map(lambda live: entered(identity, live, {SIZE.key: value}).map(lambda _: None))
                .default_value(Ok(None))
            )

        def move(travel: Travel) -> Outcome[None]:
            x, y = travel.x - center_x, travel.y - center_y
            delta = (hypot(x, y) - hypot(x - travel.dx, y - travel.dy)) / extent
            value = initial + delta * (0.1 if travel.precise else 1.0)
            return write(min(max(round(value * 20.0) / 20.0 if travel.snapped else value, 0.0), 1.0))

        return Drag(move=move, cancel=lambda: write(initial))

    return read_bloom_ring(identity, context).map(lambda snapshot: root_in(bpy.types.Scene, context).map2(lambda scene, held: bound(scene, *held), snapshot))


# --- [COMPOSITION] ----------------------------------------------------------------------

bloom: Final = CompositorEffect(
    Bloom,
    interface=Interface(inputs=(SCATTER, SIZE), panels=(LENS_DIRT,)),
    synonyms=("glow", "glare", "soft light", "diffusion"),
    main=path_key(SCATTER),
    usual=(0.0, 0.25),
    registers=(DIRT_FIELDS, BloomRingGizmoGroup()),
)
glare: Final = CompositorEffect(
    Glare,
    interface=Interface(inputs=(APERTURE,), panels=(VEIL,)),
    synonyms=("glare", "veiling", "scatter", "wash", "haze", "diffraction"),
    main=path_key(VEIL, VEIL_SIZE),
    usual=(0.0, 1.0),
    registers=(KERNELS,),
)
star_glare: Final = CompositorEffect(
    StarGlare,
    interface=Interface(inputs=(STAR_STRENGTH, STAR_RECOVERY), panels=(STAR_HIGHLIGHTS,)),
    synonyms=("starburst", "diffraction", "sunstar", "star glare", "glare"),
    main=path_key(STAR_STRENGTH),
    usual=(0.0, 2.0),
    registers=(STAR_KERNELS,),
)
ghosts: Final = CompositorEffect(
    Ghosts,
    interface=Interface(
        inputs=(
            STRENGTH,
            Socket(key="iterations", kind=StockInput(node=bpy.types.CompositorNodeGlare, input="Iterations")),
            Socket(key="color_modulation", kind=StockInput(node=bpy.types.CompositorNodeGlare, input="Color Modulation")),
        ),
        panels=(GHOST_HIGHLIGHTS,),
    ),
    synonyms=("lens ghosts", "reflections", "flare"),
    main=path_key(STRENGTH),
    usual=(0.0, 2.0),
)
halation: Final = CompositorEffect(
    Halation, interface=Interface(inputs=(RADIUS, COLOR), panels=(HALO_HIGHLIGHTS,)), synonyms=("film glow", "red fringe", "cinestill"), main=path_key(RADIUS), usual=(0.002, 0.02)
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SCATTER", "SIZE", "BloomRingGizmoGroup", "bloom", "ghosts", "glare", "halation", "star_glare"]
