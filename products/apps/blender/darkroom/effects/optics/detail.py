"""Render noise and fine detail: firefly suppression and guided Open Image Denoise over the frame, light passes, or light groups, and Laplace sharpening."""

from collections.abc import Callable
import functools
from typing import Final, override

import bpy
from expression import NOTHING, Option, Some

from rasm.blender.data.lifecycle.identity import Key
from rasm.blender.data.rna.snapshots import Snapshot
from rasm.blender.nodes.groups import built, placed
from rasm.blender.nodes.interface import Interface, InterfacePanel, item_key, Socket
from rasm.blender.nodes.items import MenuItem
from rasm.blender.nodes.reconcile import NodeGroup
from rasm.blender.nodes.stock import StockInput
from rasm.blender.nodes.terms import Expr, group_input, math, menu, mixed, Scalar, switched, vector, where
from rasm.blender.render.compositor.color_ops import COLOR_INPUT, COLOR_RESULT
from rasm.blender.render.compositor.effects import CompositorEffect, CompositorRecord, EffectScale, ResultOverBase
from rasm.blender.render.compositor.filters import filtered, ranked
from rasm.blender.render.compositor.holds import Holds
from rasm.blender.render.compositor.inputs import GraphInputs, path_key
from rasm.blender.render.compositor.masks import BLEND, LUMINANCE, luminance, luminance_group, OPACITY
from rasm.blender.render.compositor.stack_graph import TermFiltering
from rasm.blender.render.layers.passes import DENOISING_ALBEDO, DENOISING_NORMAL, Family, LightSlot, PassFlags, PassRequest
from rasm.blender.render.layers.recombination import LightGroups, Lobes, Recombined, TermFilter, TERMS
from rasm.records.faults import Outcome

from ..grade.exposure import LATER, later

# --- [CONSTANTS] ------------------------------------------------------------------------

# --- [SPATIAL]

NOISY: Final = Socket(key="noisy", kind=bpy.types.NodeSocketColor)
ALBEDO: Final = Socket(key="albedo", kind=bpy.types.NodeSocketColor)
NORMAL: Final = Socket(key="normal", kind=bpy.types.NodeSocketVector)
RING: Final = tuple((float(dx), float(dy)) for dy in range(-2, 3) for dx in range(-2, 3) if max(abs(dx), abs(dy)) == 2)
UNGUIDED: Final = MenuItem(name="None")
ALBEDO_GUIDED: Final = MenuItem(name="Albedo")
FULLY_GUIDED: Final = MenuItem(name="Albedo and Normal")
GUIDES: Final = Socket(key="guides", kind=bpy.types.NodeSocketMenu, description="Passes guiding filter", default_value=FULLY_GUIDED.name, items=(UNGUIDED, ALBEDO_GUIDED, FULLY_GUIDED))
PREFILTER: Final = Socket(key="prefilter", kind=StockInput(node=bpy.types.CompositorNodeDenoise, input="Prefilter"))
QUALITY: Final = Socket(key="quality", kind=StockInput(node=bpy.types.CompositorNodeDenoise, input="Quality"))
FILTER: Final = Interface(inputs=(GUIDES, PREFILTER, QUALITY))
THRESHOLD: Final = Socket(key="threshold", kind=bpy.types.NodeSocketFloat, description="Luminance over fourth brightest ring neighbor", min_value=1.0, max_value=10.0, default_value=2.0)
FIREFLIES: Final = InterfacePanel.of("fireflies", Interface(inputs=(THRESHOLD,)), description="Firefly suppression before filtering", toggle=Some(True))
FRAME: Final = InterfacePanel.of("frame", FILTER, description="Incoming frame denoised as one image")
LIGHT_PASSES: Final = InterfacePanel.of(
    "light_passes",
    Interface(
        panels=tuple(
            InterfacePanel.of(term.key, FILTER, description=f"Filter over {term.title.lower()} light", toggle=Some(any(key == term.key and isinstance(held, Family) for key, held, _ in TERMS)))
            for term in Recombined(layer="", recombination=Lobes()).interface.panels
        )
    ),
    description="Light terms of a recombined layer filtered before they sum, one filter per recombined term",
)
LIGHT_GROUPS: Final = InterfacePanel.of("light_groups", FILTER, description="Light-group passes of a recombined layer filtered before they sum")
TARGETS: Final = Interface(panels=(FRAME, LIGHT_PASSES, LIGHT_GROUPS))
TARGET: Final = Socket(key="target", kind=bpy.types.NodeSocketMenu, description="Frame or recombined light terms to denoise", default_value=FRAME.title, items=TARGETS.menu.items)

# --- [SHARPENING]

SHARPNESS: Final = Socket(key="sharpness", kind=bpy.types.NodeSocketFloat, description="Gain of each pixel's difference from the mean of its eight neighbors", min_value=0.0, max_value=10.0)

# --- [MODELS] ---------------------------------------------------------------------------

# --- [SPATIAL]


class SpatialDenoise(CompositorRecord, frozen=True, kw_only=True):
    """Guided spatial denoising after optional firefly suppression."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[ResultOverBase]:
        """Filters the frame under its target over the noisy frame as base, the light-term targets passing the stage input to the layer that filters its terms."""

        def targeted(group: NodeGroup) -> ResultOverBase:
            frame = denoised(group, group_input, FRAME.key, shell.color, guide_passes(shell.render, NOTHING)).keyed("target_frame")
            chosen = shell.menu(TARGET, cases={FRAME.item: frame, LIGHT_PASSES.item: shell.color, LIGHT_GROUPS.item: shell.color}).keyed("target")
            return ResultOverBase(result=chosen, base=switched(chosen.at(FRAME.title), shell.color, frame.at(NOISY.key, bpy.types.NodeSocketColor)).keyed("frame_base"))

        return luminance_group(shell.config).bind(denoiser).map(targeted)

    requested = staticmethod(PassRequest.denoising)


# --- [SHARPENING]


class Sharpen(CompositorRecord, frozen=True, kw_only=True):
    """Laplace sharpening attenuated by exposed luminance steps."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Adds the Laplace response scaled by sharpness, gated by the Sobel step of luminance under the later exposure gain."""
        source = shell.color

        def gated(level: Expr) -> Expr:
            gate = math("SUBTRACT", 1.0, shell.input(LATER) * filtered(level, "Sobel")["Red"] * 0.25, clamp=True)
            return vector("MULTIPLY_ADD", filtered(source, "Laplace"), shell.input(SHARPNESS) * gate, source)

        return luminance(shell.config, source).map(gated)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SPATIAL]


def denoiser(luminance: NodeGroup) -> Outcome[NodeGroup]:
    """Builds the shared firefly and guided denoiser group.

    Fireflies scale toward the fourth brightest valid luminance on the 5x5 ring.

    Args:
        luminance: Working luminance group with image input and luminance output.

    Returns:
        Group with filtered and firefly-cleaned outputs, or graph faults.
    """
    image = group_input(COLOR_INPUT.key, bpy.types.NodeSocketColor)
    level = placed(luminance, {COLOR_INPUT.key: image}, LUMINANCE.key)
    rank, lit = 4, 0.0001
    fourth, valid = ranked(level, RING, rank)
    marked = (level > fourth * group_input(path_key(FIREFLIES, THRESHOLD))) * (1.0 - (level < lit)) * (1.0 - (valid < float(rank)))
    cleaned = switched(group_input(FIREFLIES.key), image, mixed(1.0, image, where(marked, fourth / level, 1.0), blend="MULTIPLY"))
    guide = group_input(ALBEDO.key, bpy.types.NodeSocketColor)
    albedo = menu(group_input(GUIDES.key), {UNGUIDED: (0.8, 0.8, 0.8, 1.0), ALBEDO_GUIDED: guide, FULLY_GUIDED: guide})
    normal = switched(albedo.at(FULLY_GUIDED.name), (0.0, 0.0, 0.0), group_input(NORMAL.key, bpy.types.NodeSocketVector))
    filtered = Expr(
        kind=bpy.types.CompositorNodeDenoise,
        inputs=(("Image", cleaned), ("Albedo", albedo), ("Normal", normal), ("Prefilter", group_input(PREFILTER.key)), ("Quality", group_input(QUALITY.key))),
        socket="Image",
        socket_type=bpy.types.NodeSocketColor,
    )
    interface = Interface(outputs=(COLOR_RESULT, NOISY), inputs=(COLOR_INPUT, ALBEDO, NORMAL, *FILTER.inputs), panels=(FIREFLIES,))
    return built("denoiser", interface, {COLOR_RESULT.key: filtered, NOISY.key: cleaned}, bpy.types.CompositorNodeTree)


def guide_passes(render: Expr, family: Option[Family]) -> tuple[Expr, Expr]:
    """Cycles denoising albedo and normal of a render layer, a family's color pass as the albedo of its term."""
    albedo = family.map(lambda held: min((flag.prop.name for flag in PassFlags.of().families[held][LightSlot.COLOR]), default=DENOISING_ALBEDO)).default_value(DENOISING_ALBEDO)
    return render.at(albedo, bpy.types.NodeSocketColor), render.at(DENOISING_NORMAL, bpy.types.NodeSocketVector)


def denoised(group: NodeGroup, read: Callable[[Key], Scalar], filter_at: Key, source: Scalar, guides: tuple[Expr, Expr]) -> Expr:
    """Places the denoiser group over a source, its filter controls read under `filter_at` and the firefly controls at the record root."""
    albedo, normal = guides
    controls = {socket.key: read(item_key(filter_at, socket.key)) for socket in FILTER.inputs} | {key: read(key) for key, _, _, _ in Interface(panels=(FIREFLIES,)).walked()}
    return placed(group, {COLOR_INPUT.key: source, ALBEDO.key: albedo, NORMAL.key: normal} | controls, COLOR_RESULT.key)


# --- [LAYERS]


def filtered_term(source: Recombined, read: Callable[[Key], Expr], chosen: Expr, group: NodeGroup, key: Key, held: Expr, family: Option[Family], render: Expr) -> Expr:
    """Filters one recombined term through the denoiser group while the effect's target selects its light passes or light groups."""
    match source.recombination:
        case Lobes():
            at, active = path_key(LIGHT_PASSES, key), chosen.at(LIGHT_PASSES.title) * read(path_key(LIGHT_PASSES, key))
        case LightGroups():
            at, active = LIGHT_GROUPS.key, chosen.at(LIGHT_GROUPS.title)
    cleaned = denoised(group, read, at, held, guide_passes(render, family))
    return switched(active, held, mixed(read(item_key(BLEND, OPACITY.key)), cleaned.at(NOISY.key, bpy.types.NodeSocketColor), cleaned))


def term_filter(source: Recombined, read: Callable[[Key], Expr], luminance: NodeGroup) -> Outcome[TermFilter]:
    """Filters a recombined layer's terms through its denoise effect while the effect targets light passes or light groups."""
    targets = menu(read(TARGET.key), dict.fromkeys(TARGETS.menu.items, 0.0))
    return denoiser(luminance).map(lambda group: functools.partial(filtered_term, source, read, targets, group))


# --- [COMPOSITION] ----------------------------------------------------------------------

spatial_denoise: Final = CompositorEffect(
    SpatialDenoise,
    interface=Interface(inputs=(TARGET,), panels=(FIREFLIES, *TARGETS.panels)),
    scale=EffectScale.FINE,
    synonyms=("denoise", "noise reduction", "oidn", "fireflies", "grain removal", "clean"),
    main=path_key(FIREFLIES, THRESHOLD),
    usual=(1.5, 4.0),
    holds=Holds(scene=Snapshot.of(bpy.types.Scene, {("cycles", "use_denoising"): False})),
)
filtering: Final = TermFiltering(record=SpatialDenoise, filter=term_filter)
sharpen: Final = CompositorEffect(
    Sharpen,
    interface=Interface(inputs=(SHARPNESS, LATER)),
    scale=EffectScale.FINE,
    synonyms=("sharpen", "sharpness", "unsharp mask", "crisp", "detail", "clarity", "laplace"),
    main=path_key(SHARPNESS),
    usual=(0.25, 1.5),
    animates=Some(later),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Sharpen", "SpatialDenoise", "filtering", "sharpen", "spatial_denoise"]
