"""Render noise and fine detail: firefly removal with guided denoising of a frame or its light passes, and sharpening."""

from collections.abc import Callable, Mapping
from enum import auto
from typing import Annotated, Final, override

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec

from rasm.compositing.effects.color.exposure import LATER, later
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.inputs import DerivedInputs
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import CompositorRecord, EffectScale, ResultOverBase
from rasm.compositing.effects.scene_settings import Holds
from rasm.compositing.operations.blending import BLEND, OPACITY
from rasm.compositing.operations.filters import denoised, filtered, ranked
from rasm.compositing.operations.masks import LUMINANCE, luminance
from rasm.compositing.stacks.graph import TermFiltering
from rasm.compositing.stacks.recombination import LightGroups, Lobes, Recombined, TermFilter
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.datablocks.snapshots.records import Snapshot
from rasm.nodes.expressions.conditions import menu_switch, switch, where
from rasm.nodes.expressions.values import Expr, Input, math, mix, vector_math
from rasm.nodes.groups.definitions import NodeGroup
from rasm.nodes.groups.functions import node_group
from rasm.nodes.interfaces.controls import controls, item_key, replace_controls
from rasm.nodes.interfaces.menus import MenuItem
from rasm.nodes.interfaces.sockets import NodeInput, PanelToggle
from rasm.records.faults import Outcome
from rasm.records.fields import Identifier
from rasm.render.compositor_effects import COLOR_INPUT
from rasm.render.view_layers.passes import denoising_guides, Family, PassRequest

# --- [VALUES] ---------------------------------------------------------------------------

NEUTRAL: Final = ((0.8, 0.8, 0.8, 1.0), (0.0, 0.0, 0.0))
RING: Final = tuple((float(dx), float(dy)) for dy in range(-2, 3) for dx in range(-2, 3) if max(abs(dx), abs(dy)) == 2)

# --- [TYPES] ----------------------------------------------------------------------------


class DenoisingGuides(DescribedEnum):
    """Render passes that tell the filter detail from noise."""

    NONE = auto(), "The picture alone"
    ALBEDO = auto(), "Surface color, which keeps textures"
    ALBEDO_AND_NORMAL = auto(), "Surface color and direction, which also keep relief"


class Filter(msgspec.Struct, frozen=True, kw_only=True):
    """Settings of Open Image Denoise."""

    guides: Input[DenoisingGuides] = DenoisingGuides.ALBEDO_AND_NORMAL
    hdr: Annotated[Input[bool], NodeInput(node=bpy.types.CompositorNodeDenoise, input="HDR")] = True
    prefilter: Annotated[Input[str], NodeInput(node=bpy.types.CompositorNodeDenoise, input="Prefilter")] = "Accurate"
    quality: Annotated[Input[str], NodeInput(node=bpy.types.CompositorNodeDenoise, input="Quality")] = "Follow Scene"


class OptionalFilter(Filter, frozen=True, kw_only=True):
    """Settings of one light term, left noisy when off."""

    use: PanelToggle = True


class LightPasses(msgspec.Struct, frozen=True, kw_only=True):
    """One filter for each light pass of a recombined layer, run before they are summed."""

    diffuse: OptionalFilter = OptionalFilter()
    glossy: OptionalFilter = OptionalFilter()
    transmission: OptionalFilter = OptionalFilter()
    volume: OptionalFilter = OptionalFilter()
    emission: OptionalFilter = OptionalFilter(use=False)
    environment: OptionalFilter = OptionalFilter(use=False)
    occlusion: OptionalFilter = OptionalFilter(use=False)


class Fireflies(msgspec.Struct, frozen=True, kw_only=True):
    """Removal of single bright pixels before the filter smears them."""

    use: PanelToggle = True
    threshold: Annotated[Input[float], msgspec.Meta(ge=1.0, le=10.0, description="How many times brighter than the fourth brightest pixel two away a pixel must be", extra={"usual": (1.5, 4.0)})] = 2.0


class DenoisingTarget(DescribedEnum):
    """What is denoised."""

    FRAME = auto(), "The picture as one image"
    LIGHT_PASSES = auto(), "Each light pass of a recombined layer by its own settings"
    LIGHT_GROUPS = auto(), "Each light group of a recombined layer"


class Denoise(CompositorRecord, frozen=True, kw_only=True):
    """Removes fireflies, then render noise, guided by the surfaces of the scene."""

    target: Input[DenoisingTarget] = DenoisingTarget.FRAME
    fireflies: Fireflies = Fireflies()
    frame: Filter = Filter()
    light_passes: LightPasses = LightPasses()
    light_groups: Filter = Filter()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[ResultOverBase]:
        """Filters the frame, to be mixed over the picture without its fireflies. A layer that filters its own terms passes through."""

        def targeted(level: Expr) -> ResultOverBase:
            clean = denoiser(inputs.color, level, *guide_passes(inputs.render, inputs.passes), self.frame, self.fireflies)
            result = menu_switch(self.target, {DenoisingTarget.FRAME: clean, DenoisingTarget.LIGHT_PASSES: inputs.color, DenoisingTarget.LIGHT_GROUPS: inputs.color})
            return ResultOverBase(result=result, base=switch(result.at(MenuItem.of(DenoisingTarget.FRAME).name), inputs.color, clean.at("noisy", bpy.types.NodeSocketColor)))

        return luminance(inputs.config, inputs.color).map(targeted)

    @staticmethod
    @override
    def requested(layer: str) -> Outcome[PassRequest]:
        """Requests the albedo and normal the engine stores for its denoiser."""
        return Ok(msgspec.structs.replace(PassRequest.denoising(), layer=layer))


class Sharpen(CompositorRecord, frozen=True, kw_only=True):
    """Raises fine contrast, easing off at hard edges so they gain no halo."""

    sharpness: Annotated[Input[float], msgspec.Meta(ge=0.0, le=10.0, description="Gain of each pixel's difference from its eight neighbors", extra={"usual": (0.0, 1.5)})] = 0.3

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Adds the difference, held back by the step in luminance under the exposure still to come."""
        source = inputs.color

        def sharpened(level: Expr) -> Expr:
            held = math("SUBTRACT", 1.0, inputs.input(LATER) * filtered(level, "Sobel")["Red"] * 0.25, clamp=True)
            return vector_math("MULTIPLY_ADD", filtered(source, "Laplace"), held * self.sharpness, source)

        return luminance(inputs.config, source).map(sharpened)


# --- [OPERATIONS] -----------------------------------------------------------------------


@node_group(bpy.types.CompositorNodeTree)
def denoiser(
    image: Annotated[Expr, bpy.types.NodeSocketColor],
    level: Expr,
    albedo: Annotated[Input[tuple[float, float, float, float]], bpy.types.NodeSocketColor],
    normal: Annotated[Input[tuple[float, float, float]], bpy.types.NodeSocketVector],
    settings: Filter = Filter(),
    fireflies: Fireflies = Fireflies(),
) -> Mapping[Identifier, Expr]:
    """Dims fireflies to the fourth brightest pixel two away, then denoises under the guides.

    Args:
        image: Noisy picture.
        level: Its luminance.
        albedo: Surface color.
        normal: Surface direction.
        settings: Settings of the filter.
        fireflies: Settings of the firefly removal.

    Returns:
        The denoised picture, and the picture without fireflies as `noisy`.
    """
    rank, dark = 4, 0.0001
    fourth, valid = ranked(level, RING, rank)
    marked = (level > fourth * fireflies.threshold) * (1.0 - (level < dark)) * (1.0 - (valid < float(rank)))
    clean = switch(fireflies.use, image, mix(1.0, image, where(marked, fourth / level, 1.0), blend="MULTIPLY"))
    color = menu_switch(settings.guides, {DenoisingGuides.NONE: NEUTRAL[0], DenoisingGuides.ALBEDO: albedo, DenoisingGuides.ALBEDO_AND_NORMAL: albedo})
    direction = switch(color.at(MenuItem.of(DenoisingGuides.ALBEDO_AND_NORMAL).name), NEUTRAL[1], normal)
    return {"color": denoised(clean, albedo=color, normal=direction, hdr=settings.hdr, prefilter=settings.prefilter, quality=settings.quality), "noisy": clean}


def guide_passes(render: Expr, outputs: Mapping[str, str], family: Option[Family] = NOTHING) -> tuple[Input[tuple[float, float, float, float]], Input[tuple[float, float, float]]]:
    """Returns the albedo and normal guides the engine rendered, neutral ones where it rendered none."""
    albedo, normal = denoising_guides(outputs, family.to_optional())
    return (render.at(albedo, bpy.types.NodeSocketColor) if albedo is not None else NEUTRAL[0], render.at(normal, bpy.types.NodeSocketVector) if normal is not None else NEUTRAL[1])


def term_filter(source: Recombined, read: Callable[[Identifier], Expr], luminance: NodeGroup) -> Outcome[TermFilter]:
    """Filters the terms of a recombined layer while a Denoise effect on it targets light passes or light groups."""
    held = replace_controls(Denoise(), {key: read(key) for key, _ in controls(Denoise())})
    targets, opacity = menu_switch(held.target, dict.fromkeys(DenoisingTarget, 0.0)), read(item_key(BLEND, OPACITY.key))

    def filtered(key: Identifier, term: Expr, family: Option[Family], render: Expr, outputs: Mapping[str, str]) -> Expr:
        """Filters one term by its own settings, or returns it as rendered while the effect targets something else."""
        match source.recombination:
            case Lobes():
                settings = getattr(held.light_passes, key)
                active = targets.at(MenuItem.of(DenoisingTarget.LIGHT_PASSES).name) * settings.use
            case LightGroups():
                settings, active = held.light_groups, targets.at(MenuItem.of(DenoisingTarget.LIGHT_GROUPS).name)
        level = luminance.node({COLOR_INPUT.key: term}, LUMINANCE.key)
        clean = denoiser(term, level, *guide_passes(render, outputs, family), settings, held.fireflies)
        return switch(active, term, mix(opacity, clean.at("noisy", bpy.types.NodeSocketColor), clean))

    return Ok(filtered)


# --- [COMPOSITION] ----------------------------------------------------------------------

denoise: Final = CompositorEffect(
    Denoise,
    category="Filter",
    main=(Denoise.fireflies, Fireflies.threshold),
    scale=EffectScale.FINE,
    synonyms=("noise reduction", "oidn", "fireflies", "grain removal", "clean", "spatial denoise"),
    holds=Holds(scene=Snapshot.of(bpy.types.Scene, {"cycles.use_denoising": False})),
)
filtering: Final = TermFiltering(record=Denoise, filter=term_filter)
sharpen: Final = CompositorEffect(
    Sharpen,
    category="Filter",
    scale=EffectScale.FINE,
    synonyms=("sharpness", "unsharp mask", "crisp", "detail", "clarity", "laplace"),
    derives=(DerivedInputs(of=lambda _addon, _scene, _entry: Ok({}), sockets=(LATER,)),),
    animates=Some(later),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Denoise", "DenoisingGuides", "DenoisingTarget", "Sharpen", "denoise", "filtering", "sharpen"]
