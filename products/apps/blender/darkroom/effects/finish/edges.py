"""Lines from rendered depth, identity, normal, and perceptual image discontinuities over optional edge-preserving paint, plus a standalone geometry outline from depth and normal passes."""

from collections.abc import Callable
from enum import auto, Enum
from functools import partial
from typing import Annotated, Final, override

import bpy
from expression import Ok, Option, Some
import msgspec
import numpy

from rasm.blender.data.rna.descriptors import Descriptor
from rasm.blender.nodes.content import Ramp
from rasm.blender.nodes.interface import Interface, InterfacePanel, Socket
from rasm.blender.nodes.items import MenuItem
from rasm.blender.nodes.matrices import cell
from rasm.blender.nodes.stock import StockInput
from rasm.blender.nodes.terms import Component, Expr, math, mixed, rgba, Scalar, switched, vector, xyz
from rasm.blender.render.compositor.coordinates import dimensions, uv_mapped
from rasm.blender.render.compositor.effects import CompositorEffect, CompositorRecord, EffectScale, Mix
from rasm.blender.render.compositor.filters import blurred, filtered
from rasm.blender.render.compositor.inputs import FRAME_SCALE, GraphInputs, path_key
from rasm.blender.render.compositor.optics import camera_info
from rasm.blender.render.layers.passes import CryptomatteKind, PassRequest
from rasm.records.faults import accumulated, Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------


class IdSource(Enum):
    """Passes object and material terms compare."""

    CRYPTOMATTE = auto()
    INDEX = auto()

    def requested(self, layer: str) -> PassRequest:
        """Requests the object and material passes of the source with the engines writing them."""
        kinds = CryptomatteKind.OBJECT | CryptomatteKind.MATERIAL
        return PassRequest.indexed(layer, kinds) if self is IdSource.INDEX else PassRequest.matted(layer, kinds)

    def pass_name(self, entity: CryptomatteKind) -> Option[str]:
        """Render pass holding the entity's identities: its index pass, or its first Cryptomatte rank."""
        return entity.index.map(lambda held: held[1]) if self is IdSource.INDEX else Some(f"{entity.pass_name}00")


# --- [CONSTANTS] ------------------------------------------------------------------------

NORMAL: Final = Descriptor(root=bpy.types.ViewLayer, prop=bpy.types.ViewLayer.bl_rna.properties["use_pass_normal"])
FRAME_WIDTH: Final = MenuItem(name="Frame", description="Line width as a frame share")
WORLD_WIDTH: Final = MenuItem(name="World", description="Line width as a surface length, narrowing with camera distance")
PIXEL_WIDTH: Final = MenuItem(name="Pixels", description="Contour width in screen pixels")
CENTER: Final = MenuItem(name="Center")
INSIDE: Final = MenuItem(name="Inside")
OUTSIDE: Final = MenuItem(name="Outside")
TYPE: Final = Socket(key="type", kind=StockInput(node=bpy.types.CompositorNodeKuwahara, input="Type"))
SIZE: Final = Socket(key="size", kind=bpy.types.NodeSocketFloat, description="Filter window radius over greater frame side", min_value=0.0, default_value=1 / 320)
UNIFORMITY: Final = Socket(key="uniformity", kind=bpy.types.NodeSocketFloat, description="Stroke direction smoothing radius over greater frame side", min_value=0.0, default_value=1 / 480)
SHARPNESS: Final = Socket(key="sharpness", kind=StockInput(node=bpy.types.CompositorNodeKuwahara, input="Sharpness"))
ECCENTRICITY: Final = Socket(key="eccentricity", kind=StockInput(node=bpy.types.CompositorNodeKuwahara, input="Eccentricity"))
HIGH_PRECISION: Final = Socket(key="high_precision", kind=StockInput(node=bpy.types.CompositorNodeKuwahara, input="High Precision"))
ANISOTROPIC: Final = InterfacePanel.of("anisotropic", Interface(inputs=(UNIFORMITY, SHARPNESS, ECCENTRICITY)))
CLASSIC: Final = InterfacePanel.of("classic", Interface(inputs=(HIGH_PRECISION,)))
PAINT: Final = InterfacePanel.of("paint", Interface(inputs=(TYPE, SIZE), panels=(ANISOTROPIC, CLASSIC)), description="Kuwahara smoothing preserving edges before lines", toggle=Some(False))
COLOR: Final = Socket(key="color", kind=bpy.types.NodeSocketColor, description="Line display color", default_value=(0.0, 0.0, 0.0, 1.0))
WIDTH: Final = Socket(key="width", kind=bpy.types.NodeSocketMenu, description="Line width as a frame share or a surface length", default_value=FRAME_WIDTH.name, items=(FRAME_WIDTH, WORLD_WIDTH))
FRAME_SHARE: Final = Socket(key="frame_width", kind=bpy.types.NodeSocketFloat, description="Line width over greater frame side", min_value=0.0, default_value=1 / 640)
WORLD_LENGTH: Final = Socket(key="world_width", kind=bpy.types.NodeSocketFloatDistance, description="Line width on surface", min_value=0.0, default_value=0.00635)
LIMIT: Final = Socket(key="limit", kind=bpy.types.NodeSocketFloat, description="Width limit near camera over greater frame side", min_value=0.0, default_value=1 / 240)
LINE: Final = (COLOR, WIDTH, FRAME_SHARE, WORLD_LENGTH, LIMIT)
OUTLINE_UNITS: Final = Socket(key="units", kind=bpy.types.NodeSocketMenu, description="Contour width in pixels or world scene units", default_value=PIXEL_WIDTH.name, items=(PIXEL_WIDTH, WORLD_WIDTH))
PIXEL_SIZE: Final = Socket(key="pixel_width", kind=bpy.types.NodeSocketFloat, description="Contour width in pixels", min_value=0.0, default_value=1.5)
PIXEL_LIMIT: Final = Socket(key="pixel_limit", kind=bpy.types.NodeSocketFloat, description="Maximum world-unit contour width in pixels near camera", min_value=0.0, default_value=16.0)
OBJECTS: Final = Socket(key="objects", name="Object Changes", kind=bpy.types.NodeSocketBool, description="Lines at object boundaries")
MATERIALS: Final = Socket(key="materials", name="Material Changes", kind=bpy.types.NodeSocketBool, description="Lines at material boundaries")
PLACEMENT: Final = Socket(
    key="placement", kind=bpy.types.NodeSocketMenu, description="Contour side outer lines cover, inside on nearer surface", default_value=CENTER.name, items=(CENTER, INSIDE, OUTSIDE)
)
GAP: Final = Socket(key="value", name="Depth Gap", kind=bpy.types.NodeSocketFloatFactor, default_value=0.05)
DEPTH_GAP: Final = InterfacePanel.of("depth_gap", Interface(inputs=(GAP,)), description="Least relative gap (1 - near/far) at occluding surface", toggle=Some(True))
ANGLE: Final = Socket(key="value", name="Crease Angle", kind=bpy.types.NodeSocketFloatAngle, min_value=0.0, max_value=numpy.pi, default_value=float(numpy.pi - numpy.radians(134.4)))
CREASE_ANGLE: Final = InterfacePanel.of("crease_angle", Interface(inputs=(ANGLE,)), description="Least neighboring normal angle drawing a line", toggle=Some(True))
CHANGE: Final = Socket(key="value", name="Contrast", kind=bpy.types.NodeSocketFloatFactor, default_value=0.1)
CONTRAST: Final = InterfacePanel.of("contrast", Interface(inputs=(CHANGE,)), description="Least perceptual Sobel contour step, 1 from black to white", toggle=Some(False))
OUTER: Final = InterfacePanel.of(
    "outer", Interface(inputs=(OBJECTS, *LINE, PLACEMENT), panels=(DEPTH_GAP,)), name="Outer Lines", description="Lines at occluding surfaces and object boundaries", toggle=Some(True)
)
INNER: Final = InterfacePanel.of(
    "inner",
    Interface(inputs=(MATERIALS, *LINE), panels=(CREASE_ANGLE, CONTRAST)).defaulted({FRAME_SHARE.key: 1 / 1280}),
    name="Inner Lines",
    description="Lines at surface turns, material boundaries, and perceptual image contrast",
    toggle=Some(True),
)
NEAR: Final = Socket(key="near", kind=bpy.types.NodeSocketFloatDistance, description="Distance at ramp position 1, depth d reading near / d", min_value=1e-6, default_value=3.048)
TAPER: Final = InterfacePanel.of("taper", Interface(inputs=(NEAR,)), name="Depth Taper", description="Width scaling with line depth", toggle=Some(False))
PAPER_COLOR: Final = Socket(key="value", name="Fill", kind=bpy.types.NodeSocketColor, description="Flat display color beneath lines", default_value=(1.0, 1.0, 1.0, 1.0))
UNDERLAY: Final = Socket(key="underlay", name="Underlay", kind=bpy.types.NodeSocketFloatFactor, description="Amount of separately softened luminance blended into the fill", default_value=0.0)
UNDERLAY_SOFTENING: Final = Socket(
    key="softening",
    name="Underlay Softening",
    kind=bpy.types.NodeSocketFloat,
    description="Gaussian blur radius of the luminance underlay over greater frame side",
    min_value=0.0,
    default_value=1 / 128,
)
PAPER: Final = InterfacePanel.of(
    "paper", Interface(inputs=(PAPER_COLOR, UNDERLAY, UNDERLAY_SOFTENING)), description="Flat fill color and optional softened luminance underlay beneath lines, replacing image", toggle=Some(False)
)

# --- [OPERATIONS] -----------------------------------------------------------------------


def dilated(mask: Scalar, steps: int) -> Expr:
    """Applies integer step dilation or erosion to a mask."""
    return Expr(kind=bpy.types.CompositorNodeDilateErode, inputs=(("Mask", mask), ("Size", steps), ("Type", "Steps")), socket="Mask")


def depth_contours(depth: Expr, depth_gap: Expr, orthographic: Expr) -> tuple[Expr, Expr, Expr]:
    """Returns occluding silhouette mask, nearest dilated inverse depth, and nearer-side mask from a Depth pass."""
    inverse = math("DIVIDE", 1.0, depth)
    coordinate = switched(orthographic, inverse, depth)
    occluding = math("MULTIPLY", math("DIVIDE", filtered(coordinate, "Laplace"), coordinate), 8.0 / (3.0 * float(numpy.sqrt(2.0)))) > depth_gap
    nearer = math("LESS_THAN", filtered(inverse, "Soften"), inverse * math("MULTIPLY_ADD", depth_gap, -0.25, 1.0))
    return occluding, dilated(inverse, 1), nearer


def normal_contours(normals: Expr, crease_angle: Expr) -> Expr:
    """Returns surface crease mask where neighboring normals turn past `crease_angle`."""
    return (math("GREATER_THAN", dilated(vector("LENGTH", normals), -1), 0.0)) * (vector("LENGTH", filtered(normals, "Sobel")) > math("SINE", crease_angle * 0.5) * 8.0)


def world_scale(nearest: Expr, orthographic: Expr, frame_scale: Expr) -> Expr:
    """Converts a surface world length into a greater-frame-side share at depth `1 / nearest`."""
    focal = math("MINIMUM", *(abs(cell(camera_info("Projection Matrix"), index, index)) for index in (1, 2))) * 0.5 / frame_scale
    return switched(orthographic, focal * nearest, focal)


def sdf_field(core: Expr, extent: Expr) -> tuple[Expr, Expr]:
    """Computes the pixel SDF of `core` and propagates `extent` from each nearest boundary pixel."""
    signed = Expr(kind=bpy.types.CompositorNodeMaskToSDF, inputs=(("Mask", core),), socket="SDF")
    seeded = core * extent
    step = vector("DIVIDE", (1.0, 1.0, 0.0), dimensions(seeded))
    uv = vector("MULTIPLY_ADD", signed.at("Nearest Pixel", bpy.types.NodeSocketVector), step, vector("MULTIPLY_ADD", step, (0.5, 0.5, 0.0), (0.0, 0.0, 1.0)))
    return signed, uv_mapped(seeded, uv, interpolation="Nearest")["Red"]


def centered_stroke(core: Expr, extent: Expr) -> Expr:
    """Expands a binary contour core to a centered antialiased SDF stroke of pixel width `extent`."""
    signed, width = sdf_field(core, extent)
    return math("MULTIPLY_ADD", signed, -1.0, width * 0.5, clamp=True)


def perceptual_contrast(image: Expr, threshold: Expr) -> Expr:
    """Detects perceptual contours via cube-root lightness compression and three-channel Sobel magnitude."""
    perceptual = Expr(kind=bpy.types.ShaderNodeGamma, inputs=(("Color", vector("MAXIMUM", image, (0.0, 0.0, 0.0))), ("Gamma", 1.0 / 3.0)), socket="Color", socket_type=bpy.types.NodeSocketColor)
    return math("DIVIDE", vector("LENGTH", filtered(perceptual, "Sobel")), 4.0 * float(numpy.sqrt(3.0))) > threshold


def paper_canvas(shell: GraphInputs, painted: Expr, source: Expr) -> Expr:
    """Returns flat fill color with separately softened luminance underlay when Paper is on, else `painted`."""
    fill = shell.input(PAPER, PAPER_COLOR)
    luma = Expr(kind=bpy.types.CompositorNodeRGBToBW, inputs=(("Image", source),), socket="Val")
    soft = blurred(luma, shell.space.pixel_size(shell.input(PAPER, UNDERLAY_SOFTENING)))["Red"]
    clamped = math("MINIMUM", math("MAXIMUM", soft, 0.0), 1.0)
    underlaid = mixed(shell.input(PAPER, UNDERLAY), fill, rgba(clamped, clamped, clamped, fill["Alpha"]))
    return switched(shell.input(PAPER), painted, underlaid)


def geometry_requested(layer: str) -> Outcome[PassRequest]:
    """Requests depth and normal passes at full compositor precision."""
    return Ok(PassRequest(layer=layer, flags=PassRequest.depth(layer, precise=True).flags | {NORMAL}, precise=True))


# --- [MODELS] ---------------------------------------------------------------------------


class Edges(CompositorRecord, frozen=True, kw_only=True):
    """Lines from depth, identity, normal, and perceptual image changes over optional paint and flat fill with softened luminance underlay."""

    source: Annotated[IdSource, msgspec.Meta(description="Pass identifying objects and materials")] = IdSource.CRYPTOMATTE
    taper: Annotated[Ramp, msgspec.Meta(description="Width factor over near / depth, read as each color value")] = Ramp()

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Builds painted regions, rendered and perceptual edge cores, flat fill with softened luminance underlay, and nearest-width line coverage.

        Args:
            shell: Entry image, parameter inputs, render layer, and record taper and source.

        Returns:
            Lined associated color keeping its line coverage, or the fault of an identity pass the source lacks.
        """
        frame, source = shell.space, shell.color
        depth, normals = shell.layer("Depth", bpy.types.NodeSocketFloat), shell.layer("Normal", bpy.types.NodeSocketVector)
        paint = partial(shell.input, PAINT)
        kuwahara = Expr(
            kind=bpy.types.CompositorNodeKuwahara,
            inputs=(
                ("Image", source),
                ("Type", paint(TYPE)),
                ("Size", frame.pixels(paint(SIZE))),
                ("Uniformity", math("ROUND", frame.pixels(paint(ANISOTROPIC, UNIFORMITY)))),
                ("Sharpness", paint(ANISOTROPIC, SHARPNESS)),
                ("Eccentricity", paint(ANISOTROPIC, ECCENTRICITY)),
                ("High Precision", paint(CLASSIC, HIGH_PRECISION)),
            ),
            socket="Image",
            socket_type=bpy.types.NodeSocketColor,
        )
        painted = switched(shell.input(PAINT), source, kuwahara)
        orthographic = camera_info("Is Orthographic")
        occluding, nearest, nearer = depth_contours(depth, shell.input(OUTER, DEPTH_GAP, GAP), orthographic)
        turning = normal_contours(normals, shell.input(INNER, CREASE_ANGLE, ANGLE))
        surface_scale = world_scale(nearest, orthographic, shell.input(FRAME_SCALE))
        tapering = Expr(
            kind=bpy.types.ShaderNodeValToRGB,
            inputs=(("Fac", math("MULTIPLY", shell.input(TAPER, NEAR), nearest, clamp=True)),),
            content=Some(self.taper),
            socket="Color",
            socket_type=bpy.types.NodeSocketColor,
        ).keyed("taper_ramp")
        tapered = Expr(kind=bpy.types.CompositorNodeSeparateColor, inputs=(("Image", tapering),), members={"mode": "HSV"}, socket="Blue")

        def reach(line: InterfacePanel) -> Expr:
            chosen = shell.menu(
                line, WIDTH, cases={FRAME_WIDTH: shell.input(line, FRAME_SHARE), WORLD_WIDTH: math("MINIMUM", shell.input(line, WORLD_LENGTH) * surface_scale, shell.input(line, LIMIT))}
            )
            return switched(shell.input(TAPER), frame.pixels(chosen), frame.pixels(chosen) * tapered)

        def overlaid(line: InterfacePanel, coverage: Expr, below: Expr) -> tuple[Expr, Expr]:
            smooth = Expr(kind=bpy.types.CompositorNodeAntiAliasing, inputs=(("Image", coverage),), socket="Image", socket_type=bpy.types.NodeSocketColor)
            over = Expr(
                kind=bpy.types.CompositorNodeAlphaOver, inputs=(("Background", below), ("Foreground", shell.input(line, COLOR)), ("Fac", smooth)), socket="Image", socket_type=bpy.types.NodeSocketColor
            )
            return switched(shell.input(line), below, over), math("MULTIPLY", smooth, shell.input(line))

        def drawn(passes: tuple[str, ...]) -> Expr:
            identities = xyz(*(shell.layer(name)["Red"] for name in passes))

            def changed(axis: Component, gate: Expr) -> Expr:
                return switched(gate, 0.0, dilated(identities[axis], 1) > dilated(identities[axis], -1))

            canvas = paper_canvas(shell, painted, source)
            outer_core = math("MAXIMUM", switched(shell.input(OUTER, DEPTH_GAP), 0.0, occluding), changed("X", shell.input(OUTER, OBJECTS)))
            contrasting = perceptual_contrast(painted, shell.input(INNER, CONTRAST, CHANGE))
            inner_terms = math(
                "MAXIMUM",
                math("MAXIMUM", switched(shell.input(INNER, CREASE_ANGLE), 0.0, turning), changed("Y", shell.input(INNER, MATERIALS))),
                switched(shell.input(INNER, CONTRAST), 0.0, contrasting),
            )
            inner_core = math("SUBTRACT", inner_terms, outer_core, clamp=True)
            near_core = outer_core * nearer
            outer_reach = reach(OUTER)
            (near_sdf, near_size), (far_sdf, far_size) = sdf_field(near_core, outer_reach), sdf_field(outer_core - near_core, outer_reach)
            claimed = (near_size > 0.0) * math("MULTIPLY_ADD", far_sdf - near_sdf, 0.5, 0.5, clamp=True)
            placements = {
                CENTER: centered_stroke(outer_core, outer_reach),
                INSIDE: math("SUBTRACT", near_size, near_sdf, clamp=True) * claimed,
                OUTSIDE: math("SUBTRACT", far_size, far_sdf, clamp=True) * (1.0 - claimed),
            }
            inner_drawn, inner_shown = overlaid(INNER, centered_stroke(inner_core, reach(INNER)), canvas)
            outer_drawn, outer_shown = overlaid(OUTER, shell.menu(OUTER, PLACEMENT, cases=placements), inner_drawn)
            return outer_drawn.keeping(math("MAXIMUM", inner_shown, outer_shown).keyed("lines"))

        return accumulated(
            self.source.pass_name(entity).to_result_with(partial(Fault.of, Reason.ABSENT, entity.label, member=self.source.name)) for entity in (CryptomatteKind.OBJECT, CryptomatteKind.MATERIAL)
        ).map(drawn)

    @property
    @override
    def requested(self) -> Callable[[str], Outcome[PassRequest]]:
        """Pass request for the rendered edge guides."""

        def requested(layer: str) -> Outcome[PassRequest]:
            """Requests depth, normal, and the source's identity passes with the engines that write them, at full precision."""
            identities = self.source.requested(layer)
            return Ok(msgspec.structs.replace(identities, flags=identities.flags | PassRequest.depth(layer, precise=True).flags | {NORMAL}, precise=True))

        return requested


class GeometryOutline(CompositorRecord, frozen=True, kw_only=True):
    """Geometry contours from rendered depth and normal passes, sized in pixels or world scene units."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Builds silhouette and crease contours from Depth and Normal passes over the image or paper fill."""
        frame, source = shell.space, shell.color
        depth, normals = shell.layer("Depth", bpy.types.NodeSocketFloat), shell.layer("Normal", bpy.types.NodeSocketVector)
        orthographic = camera_info("Is Orthographic")
        occluding, nearest, _ = depth_contours(depth, shell.input(DEPTH_GAP, GAP), orthographic)
        turning = normal_contours(normals, shell.input(CREASE_ANGLE, ANGLE))
        core = math("MAXIMUM", switched(shell.input(DEPTH_GAP), 0.0, occluding), switched(shell.input(CREASE_ANGLE), 0.0, turning))
        world_pixels = math("MINIMUM", frame.pixels(shell.input(WORLD_LENGTH) * world_scale(nearest, orthographic, shell.input(FRAME_SCALE))), shell.input(PIXEL_LIMIT))
        width = shell.menu(OUTLINE_UNITS, cases={PIXEL_WIDTH: shell.input(PIXEL_SIZE), WORLD_WIDTH: world_pixels})
        smooth = Expr(kind=bpy.types.CompositorNodeAntiAliasing, inputs=(("Image", centered_stroke(core, width)),), socket="Image", socket_type=bpy.types.NodeSocketColor)
        canvas = paper_canvas(shell, source, source)
        over = Expr(kind=bpy.types.CompositorNodeAlphaOver, inputs=(("Background", canvas), ("Foreground", shell.input(COLOR)), ("Fac", smooth)), socket="Image", socket_type=bpy.types.NodeSocketColor)
        return Ok(over.keeping(smooth.keyed("lines")))

    requested = staticmethod(geometry_requested)


# --- [COMPOSITION] ----------------------------------------------------------------------

edges: Final = CompositorEffect(
    Edges,
    interface=Interface(panels=(PAINT, OUTER, INNER, TAPER, PAPER)),
    mix=Mix.RESULT,
    scale=EffectScale.BROAD,
    synonyms=("lines", "ink", "contour", "toon", "cel", "sketch", "cyanotype", "kuwahara", "illustration"),
    main=path_key(OUTER, FRAME_SHARE),
    usual=(0.0005, 0.005),
)
geometry_outline: Final = CompositorEffect(
    GeometryOutline,
    interface=Interface(inputs=(COLOR, OUTLINE_UNITS, PIXEL_SIZE, WORLD_LENGTH, PIXEL_LIMIT), panels=(DEPTH_GAP, CREASE_ANGLE, PAPER)),
    mix=Mix.RESULT,
    scale=EffectScale.BROAD,
    synonyms=("outline", "silhouette", "contour", "wireframe", "technical", "depth", "normal", "blueprint", "line art"),
    main=path_key(PIXEL_SIZE),
    usual=(0.5, 4.0),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Edges", "GeometryOutline", "IdSource", "edges", "geometry_outline"]
