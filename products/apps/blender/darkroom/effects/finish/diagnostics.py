"""Diagnostic overlays: whole-stop luminance contours with highlight burn hatch, SDF mask isolation with dimmed hatched exterior, and Reach-scaled signed difference plate."""

from collections.abc import Callable
from functools import partial
from pathlib import Path
from typing import ClassVar, Final, override

import bpy
from expression import NOTHING, Ok, Option, option, Some

from rasm.blender.data.ids.images import Tag
from rasm.blender.nodes.content import Loaded
from rasm.blender.nodes.groups import placed
from rasm.blender.nodes.interface import Interface, InterfacePanel, Socket
from rasm.blender.nodes.items import MenuItem
from rasm.blender.nodes.terms import Expr, math, mixed, Scalar, switched, vector, xyz
from rasm.blender.render.compositor.color_ops import COLOR_INPUT, with_alpha
from rasm.blender.render.compositor.coordinates import dimensions, PixelGrid, uv_mapped
from rasm.blender.render.compositor.effects import CompositorEffect, CompositorRecord, EffectScale, Mix, precise, Prepared, Stage
from rasm.blender.render.compositor.inputs import FRAME_ASPECT, FRAME_SCALE, GraphInputs, path_key, toggled, value
from rasm.blender.render.compositor.masks import (
    ASPECT_SOCKET,
    KEY,
    luminance,
    outlined,
    QUALIFIED_ITEM,
    QUALIFIER,
    qualifier,
    relayed,
    SCALE_SOCKET,
    SHAPE,
    SHAPED_ITEM,
    TRANSITION,
    TRANSITIONED_ITEM,
    wipe,
)
from rasm.imaging.analysis.metering import Reach, Samples
from rasm.imaging.color.processors import GRAY
from rasm.imaging.files.buffers import fitted, pixels, rgba
from rasm.imaging.files.images import read_file
from rasm.records.faults import combined, joined, Outcome

# --- [CONSTANTS] ------------------------------------------------------------------------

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
MASK_SOURCE: Final = Socket(
    key="source", kind=bpy.types.NodeSocketMenu, description="Mask driving isolation", default_value=ALPHA_SOURCE.name, items=(ALPHA_SOURCE, SHAPED_ITEM, QUALIFIED_ITEM, TRANSITIONED_ITEM)
)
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
SHAPE_PANEL: Final = InterfacePanel.of("shape", SHAPE, name=SHAPED_ITEM.name, description=SHAPED_ITEM.description)
QUALIFIER_PANEL: Final = InterfacePanel.of("qualifier", QUALIFIER, name=QUALIFIED_ITEM.name, description=QUALIFIED_ITEM.description)
TRANSITION_PANEL: Final = InterfacePanel.of("transition", TRANSITION, name=TRANSITIONED_ITEM.name, description=TRANSITIONED_ITEM.description)

AUTO_GAIN: Final = Socket(key="auto_gain", kind=bpy.types.NodeSocketBool, description="Scale differences automatically from the 96th-percentile Reach", default_value=True)
GAIN: Final = Socket(key="gain", kind=bpy.types.NodeSocketFloat, description="Manual gain scaling (after - before) around 0.5 gray", min_value=0.0, default_value=1.0)
QUANTILE: Final = Socket(key="quantile", kind=bpy.types.NodeSocketFloatFactor, description="Difference quantile for Reach automatic gain", min_value=0.01, max_value=1.0, default_value=0.96)
CEILING: Final = Socket(key="ceiling", kind=bpy.types.NodeSocketFloat, description="Maximum automatic gain", min_value=1.0, default_value=64.0)
MEASURED_GAIN: Final = Socket(key="measured_gain", kind=bpy.types.NodeSocketFloat, description="Automatic gain measured from Reach", hide_in_modifier=True, min_value=0.0, default_value=0.0)

# --- [OPERATIONS] -----------------------------------------------------------------------


def diagonal_hatch(source: Expr, spacing: Scalar, duty: Scalar) -> Expr:
    """Returns a 45-degree pixel-space hatch mask repeating every `spacing` pixels with active share `duty`."""
    pixel = PixelGrid.of(source).point
    return math("FRACT", (pixel["X"] + pixel["Y"]) / math("MAXIMUM", spacing, 1.0)) < duty


def sdf_stroke(core: Expr, width: Scalar) -> Expr:
    """Expands a binary contour mask to pixel width `width` via `CompositorNodeMaskToSDF`, staying zero when the mask is empty."""
    signed = Expr(kind=bpy.types.CompositorNodeMaskToSDF, inputs=(("Mask", core),), socket="SDF")
    seeded = core * width
    step = vector("DIVIDE", (1.0, 1.0, 0.0), dimensions(seeded))
    uv = vector("MULTIPLY_ADD", signed.at("Nearest Pixel", bpy.types.NodeSocketVector), step, vector("MULTIPLY_ADD", step, (0.5, 0.5, 0.0), (0.0, 0.0, 1.0)))
    sampled_width = uv_mapped(seeded, uv, interpolation="Nearest")["Red"]
    return math("MULTIPLY_ADD", signed, -1.0, sampled_width * 0.5, clamp=True)


# --- [MODELS] ---------------------------------------------------------------------------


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
            right = uv_mapped(zone, grid.at((1.0, 0.0, 0.0), grid.inverse), interpolation="Nearest", extension=("Extend", "Extend"))["Red"]
            up = uv_mapped(zone, grid.at((0.0, 1.0, 0.0), grid.inverse), interpolation="Nearest", extension=("Extend", "Extend"))["Red"]
            core = math("MAXIMUM", abs(zone - right) > 0.5, abs(zone - up) > 0.5)
            smooth = Expr(kind=bpy.types.CompositorNodeAntiAliasing, inputs=(("Image", sdf_stroke(core, shell.input(CONTOUR_WIDTH))),), socket="Image", socket_type=bpy.types.NodeSocketColor)["Red"]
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
        aspect, scale = shell.input(FRAME_ASPECT), shell.input(FRAME_SCALE)

        def built(shaped_key: Expr, qualified_key: Expr, wiped_key: Expr) -> Expr:
            selected = shell.menu(MASK_SOURCE, cases={ALPHA_SOURCE: source["Alpha"], SHAPED_ITEM: shaped_key, QUALIFIED_ITEM: qualified_key, TRANSITIONED_ITEM: wiped_key})
            key = switched(shell.input(INVERT), selected, math("SUBTRACT", 1.0, selected, clamp=True))
            inside = 1.0 - (key < shell.input(THRESHOLD))
            outside = 1.0 - inside
            signed = Expr(kind=bpy.types.CompositorNodeMaskToSDF, inputs=(("Mask", inside),), socket="SDF")
            peak = Expr(kind=bpy.types.CompositorNodeLevels, inputs=(("Image", inside), ("Channel", "Red")), socket="Maximum")
            floor = Expr(kind=bpy.types.CompositorNodeLevels, inputs=(("Image", inside), ("Channel", "Red")), socket="Minimum")
            has_boundary = (peak > 0.5) * (floor < 0.5)
            raw_outline = has_boundary * math("MULTIPLY_ADD", abs(signed), -1.0, shell.input(OUTLINE_WIDTH) * 0.5, clamp=True)
            outline = Expr(kind=bpy.types.CompositorNodeAntiAliasing, inputs=(("Image", raw_outline),), socket="Image", socket_type=bpy.types.NodeSocketColor)["Red"]
            dimmed = vector("SCALE", source, 1.0 - shell.input(DIM))
            stripes = diagonal_hatch(source, shell.input(HATCH, HATCH_SPACING), shell.input(HATCH, HATCH_DUTY))
            exterior = switched(shell.input(HATCH), dimmed, mixed(stripes * shell.input(HATCH, EXTERIOR_HATCH_OPACITY), dimmed, shell.input(HATCH, EXTERIOR_HATCH_COLOR)))
            return with_alpha(mixed(outline, mixed(outside, source, exterior), shell.input(OUTLINE_COLOR)), 1.0)

        qualified = qualifier(shell.config).map(lambda group: placed(group, relayed(lambda key: source if key == COLOR_INPUT.key else shell.input(QUALIFIER_PANEL, key), group.interface), KEY.key))
        wiped = wipe().map(
            lambda group: placed(
                group, {COLOR_INPUT.key: source, ASPECT_SOCKET.key: aspect, SCALE_SOCKET.key: scale, **{socket.key: shell.input(TRANSITION_PANEL, socket) for socket in TRANSITION.inputs}}, KEY.key
            )
        )
        return combined(built, outlined(source, aspect, scale, partial(shell.input, SHAPE_PANEL)), qualified, wiped)

    requested = staticmethod(precise)


class Difference(CompositorRecord, frozen=True, kw_only=True):
    """Signed difference plate `0.5 + gain * (after - before)` with automatic gain from the 96th-percentile `Reach`."""

    prepared_when: ClassVar[Socket | None] = AUTO_GAIN
    reference: str | None = None

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Builds `clip(0.5 + gain * (after - before), 0, 1)` against the reference image or raw Render Layers Image pass."""
        after, fraction = shell.color, shell.space.fraction
        before = (
            uv_mapped(
                Expr(kind=bpy.types.CompositorNodeImage, content=Some(Loaded(path=Path(self.reference), tag=Tag())), socket="Image", socket_type=bpy.types.NodeSocketColor),
                xyz(fraction["X"], fraction["Y"], 1.0),
                extension=("Extend", "Extend"),
            )
            if self.reference is not None
            else shell.layer("Image")
        )
        diff = vector("SUBTRACT", after, before)
        absolute = abs(diff)
        channel_peak = math("MAXIMUM", math("MAXIMUM", absolute["X"], absolute["Y"]), absolute["Z"])
        peak = Expr(kind=bpy.types.CompositorNodeLevels, inputs=(("Image", channel_peak), ("Channel", "Red")), socket="Maximum")
        live_gain = switched(peak > 0.0, 1.0, math("MINIMUM", shell.input(CEILING), math("DIVIDE", 0.5, peak)))
        measured = shell.input(MEASURED_GAIN)
        active_gain = switched(shell.input(AUTO_GAIN), shell.input(GAIN), switched(measured > 0.0, live_gain, measured))
        plate = vector("ADD", vector("SCALE", diff, active_gain), (0.5, 0.5, 0.5))
        clamped = vector("MINIMUM", vector("MAXIMUM", plate, (0.0, 0.0, 0.0)), (1.0, 1.0, 1.0))
        return Ok(with_alpha(clamped, math("MAXIMUM", before["Alpha"], after["Alpha"])))

    @property
    @override
    def prepared(self) -> Callable[[Stage], Outcome[Option[Prepared]]]:
        """Measures the 96th-percentile difference Reach against the reference image to drive automatic gain."""

        def prepared(stage: Stage) -> Outcome[Option[Prepared]]:
            values = stage.values

            def measured(reference_path: Path, quantile: float, ceiling: float) -> Outcome[Prepared]:
                return joined(
                    lambda before_file, after_plane: fitted(rgba(before_file.pixels), (after_plane.shape[1], after_plane.shape[0]), exact=True).bind(
                        lambda before_plane: Reach.of(before_plane, rgba(after_plane), quantile=quantile, ceiling=ceiling).map(lambda reach: {MEASURED_GAIN.key: reach.gain})
                    ),
                    read_file(reference_path, stage.config),
                    pixels(stage.image),
                )

            return (
                option
                .of_optional(self.reference)
                .map(lambda reference: toggled(values, lambda: joined(partial(measured, Path(reference)), value(values, float, QUANTILE), value(values, float, CEILING)), AUTO_GAIN))
                .default_value(Ok(NOTHING))
            )

        return prepared

    requested = staticmethod(precise)


# --- [COMPOSITION] ----------------------------------------------------------------------

contours: Final = CompositorEffect(
    Contours,
    interface=Interface(inputs=(STEP, CONTOUR_WIDTH, CONTOUR_COLOR), panels=(BURN,)),
    mix=Mix.INPUT,
    scale=EffectScale.BROAD,
    synonyms=("exposure", "stops", "false color", "zones", "iso", "luminance", "burn", "clipping", "diagnostic"),
    main=path_key(STEP),
    usual=(0.5, 2.0),
)
isolation: Final = CompositorEffect(
    Isolation,
    interface=Interface(inputs=(MASK_SOURCE, INVERT, THRESHOLD, OUTLINE_WIDTH, OUTLINE_COLOR, DIM), panels=(HATCH, SHAPE_PANEL, QUALIFIER_PANEL, TRANSITION_PANEL)),
    mix=Mix.RESULT,
    scale=EffectScale.BROAD,
    synonyms=("mask", "matte", "outline", "sdf", "selection", "solo", "isolate", "hatch", "diagnostic"),
    main=path_key(DIM),
    usual=(0.25, 0.85),
)
difference: Final = CompositorEffect(
    Difference,
    interface=Interface(inputs=(AUTO_GAIN, GAIN, QUANTILE, CEILING, MEASURED_GAIN)),
    mix=Mix.RESULT,
    scale=EffectScale.BROAD,
    synonyms=("diff", "compare", "delta", "before", "after", "ab", "proof", "reach", "diagnostic"),
    main=path_key(GAIN),
    usual=(1.0, 16.0),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Contours", "Difference", "Isolation", "contours", "difference", "isolation"]
