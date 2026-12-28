"""Luminance contours, mask isolation, and signed difference plates."""

from contextlib import ExitStack
from functools import partial
from typing import ClassVar, Final, override

import bpy
from expression import NOTHING, Ok, Option, option, Some
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
from scipy.ndimage import affine_transform

from rasm.compositing.color.transforms import extreme, with_alpha
from rasm.compositing.effects.camera_inputs import FRAME_ASPECT, FRAME_SCALE
from rasm.compositing.effects.entries import COLOR_INPUT, Enabled
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.inputs import path_key, toggled, value
from rasm.compositing.effects.installation import CompositorEffect, precise
from rasm.compositing.effects.records import CompositorRecord, Mix, Prepared, Stage, StagedEffect
from rasm.compositing.operations.coordinates import PixelGrid, uv_mapped
from rasm.compositing.operations.masks import ASPECT_SOCKET, centered_stroke, KEY, KEYING, luminance, relayed, SCALE_SOCKET
from rasm.image_data.color.views import working_space
from rasm.image_data.pixels.conversion import normalized
from rasm.image_data.sources.files import loaded
from rasm.image_data.sources.tags import Tag
from rasm.nodes.controls.images import Loaded
from rasm.nodes.expressions.choices import switched
from rasm.nodes.expressions.placement import place_group
from rasm.nodes.expressions.terms import Expr, math, mixed, Scalar, vector, xyz
from rasm.nodes.graphs.topology import NodeGroup
from rasm.nodes.interfaces.declarations import Interface, InterfacePanel
from rasm.nodes.interfaces.menus import MenuItem
from rasm.nodes.interfaces.ports import Socket
from rasm.rasters.analysis.metering import Reach, Samples
from rasm.rasters.color.processors import converted, GRAY
from rasm.rasters.files.buffers import pixels
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import accumulated, combined, Outcome

# --- [VALUES] ---------------------------------------------------------------------------

STEP: Final = Socket(key="step", kind=bpy.types.NodeSocketFloat, description="Luminance contour spacing in stops", min_value=0.1, default_value=1.0)
CONTOUR_WIDTH: Final = Socket(key="width", kind=bpy.types.NodeSocketFloat, description="Contour line width in pixels", min_value=0.0, default_value=2.0)
CONTOUR_COLOR: Final = Socket(key="color", kind=bpy.types.NodeSocketColor, description="Contour line display color", default_value=(0.0, 0.9, 1.0, 1.0))
BURN_THRESHOLD: Final = Socket(key="threshold", kind=bpy.types.NodeSocketFloat, description="Luminance threshold above which burn hatch draws", min_value=0.0, default_value=1.0)
BURN_COLOR: Final = Socket(key="color", kind=bpy.types.NodeSocketColor, description="Burn hatch display color", default_value=(1.0, 0.15, 0.15, 1.0))
HATCH_SPACING: Final = Socket(key="spacing", kind=bpy.types.NodeSocketFloat, description="Diagonal hatch period in pixels", min_value=2.0, default_value=8.0)
HATCH_DUTY: Final = Socket(key="duty", kind=bpy.types.NodeSocketFloatFactor, description="Diagonal hatch stripe share per period", default_value=0.25)
HATCH_OPACITY: Final = Socket(key="opacity", kind=bpy.types.NodeSocketFloatFactor, description="Diagonal hatch opacity", default_value=0.85)
BURN: Final = InterfacePanel.of(
    "burn", Interface(inputs=(BURN_THRESHOLD, BURN_COLOR, HATCH_SPACING, HATCH_DUTY, HATCH_OPACITY)), description="Diagonal burn hatch where luminance exceeds threshold", toggle=Some(True)
)

ALPHA_SOURCE: Final = MenuItem(name="Alpha", description="Isolate pixels by entering alpha")
MASK_SOURCE: Final = Socket(key="source", kind=bpy.types.NodeSocketMenu, description="Mask driving isolation", default_value=ALPHA_SOURCE.name, items=(ALPHA_SOURCE, *(item for item, _, _ in KEYING)))
INVERT: Final = Socket(key="invert", kind=bpy.types.NodeSocketBool, description="Isolate mask complement")
THRESHOLD: Final = Socket(key="threshold", kind=bpy.types.NodeSocketFloatFactor, description="Mask cutoff separating isolated interior from exterior", default_value=0.5)
OUTLINE_WIDTH: Final = Socket(key="outline_width", kind=bpy.types.NodeSocketFloat, description="Boundary SDF outline width in pixels", min_value=0.0, default_value=2.0)
OUTLINE_COLOR: Final = Socket(key="outline_color", kind=bpy.types.NodeSocketColor, description="Boundary SDF outline display color", default_value=(1.0, 0.8, 0.1, 1.0))
DIM: Final = Socket(key="dim", kind=bpy.types.NodeSocketFloatFactor, description="Darkening of pixels outside the isolated region", default_value=0.65)
EXTERIOR_HATCH_COLOR: Final = Socket(key="color", kind=bpy.types.NodeSocketColor, description="Exterior hatch stripe display color", default_value=(0.65, 0.65, 0.65, 1.0))
EXTERIOR_HATCH_OPACITY: Final = Socket(key="opacity", kind=bpy.types.NodeSocketFloatFactor, description="Exterior hatch stripe opacity", default_value=0.35)
HATCH: Final = InterfacePanel.of(
    "hatch", Interface(inputs=(HATCH_SPACING, HATCH_DUTY, EXTERIOR_HATCH_OPACITY, EXTERIOR_HATCH_COLOR)), description="Diagonal hatch across exterior pixels", toggle=Some(True)
)
KEY_PANELS: Final = tuple(InterfacePanel.of(item.name.lower(), interface, name=item.name, description=item.description) for item, interface, _ in KEYING)

AUTO_GAIN: Final = Socket(key="auto_gain", kind=bpy.types.NodeSocketBool, description="Scale by peak difference live or by the reference percentile during staged renders", default_value=True)
GAIN: Final = Socket(key="gain", kind=bpy.types.NodeSocketFloat, description="Manual gain scaling (after - before) around 0.5 gray", min_value=0.0, default_value=1.0)
QUANTILE: Final = Socket(
    key="quantile", kind=bpy.types.NodeSocketFloatFactor, description="Percentile of reference differences mapped to full contrast", min_value=0.01, max_value=1.0, default_value=0.96
)
CEILING: Final = Socket(key="ceiling", kind=bpy.types.NodeSocketFloat, description="Maximum automatic gain", min_value=1.0, default_value=64.0)
MEASURED_GAIN: Final = Socket(key="measured_gain", kind=bpy.types.NodeSocketFloat, description="Automatic gain measured from Reach", hide_in_modifier=True, min_value=0.0, default_value=0.0)

# --- [TYPES] ----------------------------------------------------------------------------


class Contours(CompositorRecord, frozen=True, kw_only=True):
    """Whole-stop luminance contours over `floor(log2(Y / 0.18))` with a diagonal burn hatch above the burn threshold."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Draws luminance stop-crossing contour lines and optional highlight burn hatch over the entering image."""
        source = shell.color

        def drawn(level: Expr) -> Expr:
            positive = math("MAXIMUM", level, Samples.floor)
            zone = math("FLOOR", math("LOGARITHM", positive / GRAY, 2.0) / shell.input(STEP))
            grid = PixelGrid.of(zone)
            adjacent = (uv_mapped(zone, grid.at(step, grid.inverse), interpolation="Nearest", extension=("Extend", "Extend"))["Red"] for step in ((1.0, 0.0, 0.0), (0.0, 1.0, 0.0)))
            core = math("MAXIMUM", *(abs(zone - neighbor) > 0.5 for neighbor in adjacent))
            smooth = Expr(kind=bpy.types.CompositorNodeAntiAliasing, inputs=(("Image", centered_stroke(core, shell.input(CONTOUR_WIDTH))),), socket="Image", socket_type=bpy.types.NodeSocketColor)[
                "Red"
            ]
            stripes = diagonal_hatch(source, shell.input(BURN, HATCH_SPACING), shell.input(BURN, HATCH_DUTY))
            burned = (level > shell.input(BURN, BURN_THRESHOLD)) * stripes
            with_burn = switched(shell.input(BURN), source, mixed(burned * shell.input(BURN, HATCH_OPACITY), source, shell.input(BURN, BURN_COLOR)))
            return mixed(smooth, with_burn, shell.input(CONTOUR_COLOR))

        return luminance(shell.config, source).map(drawn)

    requested = staticmethod(precise)


class Isolation(CompositorRecord, frozen=True, kw_only=True):
    """Mask isolation drawing a `CompositorNodeMaskToSDF` boundary outline over a dimmed and diagonally hatched exterior."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Leaves the isolated mask interior intact, dims and hatches the exterior, and draws an SDF outline on the boundary."""
        source = shell.color
        frame = {COLOR_INPUT.key: source, ASPECT_SOCKET.key: shell.input(FRAME_ASPECT), SCALE_SOCKET.key: shell.input(FRAME_SCALE)}

        def built(keys: tuple[Expr, ...]) -> Expr:
            selected = shell.menu(MASK_SOURCE, cases={ALPHA_SOURCE: source["Alpha"], **dict(zip(MASK_SOURCE.items[1:], keys, strict=True))})
            key = switched(shell.input(INVERT), selected, math("SUBTRACT", 1.0, selected, clamp=True))
            inside = 1.0 - (key < shell.input(THRESHOLD))
            outside = 1.0 - inside
            signed = Expr(kind=bpy.types.CompositorNodeMaskToSDF, inputs=(("Mask", inside),), socket="SDF")
            peak = Expr(kind=bpy.types.CompositorNodeLevels, inputs=(("Image", inside), ("Channel", "Red")), socket="Maximum")
            has_boundary = (peak > 0.5) * (peak.at("Minimum") < 0.5)
            raw_outline = has_boundary * math("MULTIPLY_ADD", abs(signed), -1.0, shell.input(OUTLINE_WIDTH) * 0.5, clamp=True)
            outline = Expr(kind=bpy.types.CompositorNodeAntiAliasing, inputs=(("Image", raw_outline),), socket="Image", socket_type=bpy.types.NodeSocketColor)["Red"]
            dimmed = vector("SCALE", source, 1.0 - shell.input(DIM))
            stripes = diagonal_hatch(source, shell.input(HATCH, HATCH_SPACING), shell.input(HATCH, HATCH_DUTY))
            exterior = switched(shell.input(HATCH), dimmed, mixed(stripes * shell.input(HATCH, EXTERIOR_HATCH_OPACITY), dimmed, shell.input(HATCH, EXTERIOR_HATCH_COLOR)))
            return with_alpha(mixed(outline, mixed(outside, source, exterior), shell.input(OUTLINE_COLOR)), 1.0)

        def placed_key(panel: InterfacePanel, group: NodeGroup) -> Expr:
            return place_group(group, relayed(lambda key: frame[key] if key in frame else shell.input(panel, key), group.interface), KEY.key)

        return accumulated(build(shell.config).map(partial(placed_key, panel)) for panel, (_, _, build) in zip(KEY_PANELS, KEYING, strict=True)).map(built)

    requested = staticmethod(precise)


class Difference(StagedEffect, frozen=True, kw_only=True):
    """Displays unchanged RGB at half intensity and shows the sign and magnitude of changes."""

    prepared_when: ClassVar[Socket | None] = AUTO_GAIN
    reference: str | None = None

    @property
    @override
    def has_preparation(self) -> bool:
        return self.reference is not None

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        def mapped(path: str) -> Expr:
            image = Expr(kind=bpy.types.CompositorNodeImage, content=Some(Loaded(path=path)), socket="Image", socket_type=bpy.types.NodeSocketColor)
            fraction = shell.space.fraction
            return uv_mapped(image, xyz(fraction["X"], fraction["Y"], 1.0), extension=("Extend", "Extend"))

        after = shell.color
        before = option.of_optional(self.reference).map(mapped).default_with(lambda: shell.layer("Image"))
        diff = vector("SUBTRACT", after, before)
        before_alpha, after_alpha = before["Alpha"], after["Alpha"]
        coverage = (before_alpha > 0.0) * (after_alpha > 0.0)
        channel_peak = extreme("MAXIMUM", abs(diff)) * coverage
        peak = Expr(kind=bpy.types.CompositorNodeLevels, inputs=(("Image", channel_peak), ("Channel", "Red")), socket="Maximum")
        midpoint = 0.5
        live_gain = switched(peak > 0.0, 1.0, math("MINIMUM", shell.input(CEILING), midpoint / peak))
        measured = shell.input(MEASURED_GAIN)
        active_gain = switched(shell.input(AUTO_GAIN), shell.input(GAIN), switched(measured > 0.0, live_gain, measured))
        plate = vector("MULTIPLY_ADD", diff, active_gain, midpoint)
        clamped = vector("MINIMUM", vector("MAXIMUM", plate, 0.0), 1.0)
        return Ok(with_alpha(clamped, math("MAXIMUM", before_alpha, after_alpha), masked=True))

    @override
    def prepare(self, stage: Stage) -> Outcome[Option[Prepared]]:
        values = stage.values

        def measured(path: str, quantile: float, ceiling: float) -> Outcome[Prepared]:
            config, working = stage.config, working_space()
            data, camera = stage.rasters
            frame, window = camera.bounds, data.bounds

            def projected(file: ImageFile) -> NDArray[numpy.float32]:
                source = file.rgba()
                density = numpy.divide(source.shape[:2], (frame.top - frame.bottom, frame.right - frame.left))
                stride = density * data.step[::-1]
                offset = density * (frame.top - window.top, window.left - frame.left) + (stride - 1.0) * 0.5
                return numpy.asarray(affine_transform(source, numpy.diag((*stride, 1.0)), (*offset, 0.0), (*data.shape, source.shape[-1]), order=1, mode="nearest"), dtype=numpy.float32)

            after = pixels(stage.image).bind(partial(converted, config, working, working=PyOpenColorIO.ROLE_SCENE_LINEAR))
            with ExitStack() as scope:
                before = loaded(path, Tag(), scope=Some(scope), use=lambda image: normalized(image, config, working=working).map(projected))
                return combined(before, after).bind(partial(Reach.of, quantile=quantile, ceiling=ceiling)).map(lambda reach: {MEASURED_GAIN.key: reach.gain})

        return (
            option
            .of_optional(self.reference)
            .map(lambda reference: toggled(values, lambda: combined(value(values, float, QUANTILE), value(values, float, CEILING)).bind(partial(measured, reference)), AUTO_GAIN))
            .default_value(Ok(NOTHING))
        )

    requested = staticmethod(precise)


# --- [OPERATIONS] -----------------------------------------------------------------------


def diagonal_hatch(source: Expr, spacing: Scalar, duty: Scalar) -> Expr:
    """Returns a 45-degree pixel-space hatch mask repeating every `spacing` pixels with active share `duty`."""
    pixel = PixelGrid.of(source).point
    return math("FRACT", (pixel["X"] + pixel["Y"]) / math("MAXIMUM", spacing, 1.0)) < duty


# --- [COMPOSITION] ----------------------------------------------------------------------

contours: Final = CompositorEffect(
    Contours,
    interface=Interface(inputs=(STEP, CONTOUR_WIDTH, CONTOUR_COLOR), panels=(BURN,)),
    mix=Mix.INPUT,
    enables=frozenset({Enabled.PREVIEW}),
    synonyms=("exposure", "stops", "false color", "zones", "iso", "luminance", "burn", "clipping", "diagnostic"),
    main=path_key(STEP),
    usual=(0.5, 2.0),
)
isolation: Final = CompositorEffect(
    Isolation,
    interface=Interface(inputs=(MASK_SOURCE, INVERT, THRESHOLD, OUTLINE_WIDTH, OUTLINE_COLOR, DIM), panels=(HATCH, *KEY_PANELS)),
    mix=Mix.RESULT,
    enables=frozenset({Enabled.PREVIEW}),
    synonyms=("mask", "matte", "outline", "sdf", "selection", "solo", "isolate", "hatch", "diagnostic"),
    main=path_key(DIM),
    usual=(0.25, 0.85),
)
difference: Final = CompositorEffect(
    Difference,
    interface=Interface(inputs=(AUTO_GAIN, GAIN, QUANTILE, CEILING, MEASURED_GAIN)),
    mix=Mix.RESULT,
    enables=frozenset({Enabled.PREVIEW}),
    synonyms=("diff", "compare", "delta", "before", "after", "ab", "proof", "reach", "diagnostic"),
    main=path_key(GAIN),
    usual=(1.0, 16.0),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Difference", "contours", "difference", "isolation"]
