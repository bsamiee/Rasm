"""Render noise and fine detail: firefly removal with guided denoising of a frame or its light passes, and sharpening."""

from collections.abc import Mapping
from enum import auto
from typing import Annotated, Final, override

import bpy
from expression import Ok
import msgspec

from rasm.compositing.color.transforms import straight
from rasm.compositing.effects.color.exposure import LATER, UNDER_EXPOSURE
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, EffectScale, LightTermEffect, ResultOverBase
from rasm.compositing.effects.graphs import GraphInputs
from rasm.compositing.effects.scene_settings import Holds
from rasm.compositing.operations.filters import blurred, denoised, height_slope, ranked
from rasm.compositing.operations.masks import LUMINANCE, luminance
from rasm.compositing.stacks.recombination import LightGroups, Lobes, Recombined, TermFilter
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.datablocks.snapshots.records import Snapshot
from rasm.nodes.expressions.conditions import menu_switch, switch, where
from rasm.nodes.expressions.values import Expr, Input, math, mix, set_alpha, vector_math
from rasm.nodes.groups.definitions import node_group, NodeGroup
from rasm.nodes.interfaces.items import MenuItem
from rasm.nodes.interfaces.sockets import NodeInput, PanelToggle
from rasm.records.faults import Outcome
from rasm.records.fields import Identifier, NonNegative, Unit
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


class Denoise(LightTermEffect, frozen=True, kw_only=True):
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

        return luminance(inputs.context.config, inputs.color).map(targeted)

    @override
    def term_filter(self, source: Recombined, opacity: Input[Unit], luminance: NodeGroup, /) -> Outcome[TermFilter]:
        """Filters the terms of a layer while light passes or light groups are the target."""
        targets = menu_switch(self.target, dict.fromkeys(DenoisingTarget, 0.0))

        def filtered(key: Identifier, term: Expr, family: Family | None, render: Expr, outputs: Mapping[str, str]) -> Expr:
            """Filters one term by its own settings, or returns it as rendered while the effect targets something else."""
            match source.recombination:
                case Lobes():
                    settings = getattr(self.light_passes, key)
                    active = targets.at(MenuItem.of(DenoisingTarget.LIGHT_PASSES).name) * settings.use
                case LightGroups():
                    settings, active = self.light_groups, targets.at(MenuItem.of(DenoisingTarget.LIGHT_GROUPS).name)
            level = luminance.node({COLOR_INPUT.key: term}, LUMINANCE.key)
            clean = denoiser(term, level, *guide_passes(render, outputs, family), settings, self.fireflies)
            return switch(active, term, mix(opacity, clean.at("noisy", bpy.types.NodeSocketColor), clean))

        return Ok(filtered)

    @property
    @override
    def requested(self) -> PassRequest:
        """Requests the albedo and normal the engine stores for its denoiser."""
        return PassRequest.denoising()


class Sharpen(CompositorRecord, frozen=True, kw_only=True):
    """Raises fine contrast, easing off at hard edges so they gain no halo."""

    sharpness: Annotated[Input[float], msgspec.Meta(ge=0.0, le=10.0, description="Gain of the detail finer than the radius", extra={"usual": (0.0, 1.5)})] = 0.3
    radius: Annotated[Input[NonNegative], msgspec.Meta(description="Blur radius that tells detail from shape, over greater frame side", extra={"usual": (0.0005, 0.005)})] = 0.0014

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Adds the difference from a blur of covered color alone, held back by the step in luminance under the exposure still to come, and never takes more light than there is."""
        source, frame = inputs.color, inputs.space
        detail = vector_math("SCALE", straight(source) - straight(blurred(source, frame.pixel_size(self.radius))), source["Alpha"])

        def sharpened(level: Expr) -> Expr:
            step = vector_math("LENGTH", height_slope(level, frame, self.radius)) * self.radius
            held = math("SUBTRACT", 1.0, inputs.input(LATER) * step * 0.5, clamp=True)
            return vector_math("MAXIMUM", vector_math("MULTIPLY_ADD", detail, held * self.sharpness, source), vector_math("MINIMUM", source, 0.0))

        return luminance(inputs.context.config, source).map(sharpened)


# --- [OPERATIONS] -----------------------------------------------------------------------


@node_group(bpy.types.CompositorNodeTree)
def denoiser(
    image: Annotated[Expr, bpy.types.NodeSocketColor],
    level: Expr,
    albedo: Annotated[Input[tuple[float, float, float, float]], bpy.types.NodeSocketColor],
    normal: Annotated[Input[tuple[float, float, float]], bpy.types.NodeSocketVector],
    settings: Filter,
    fireflies: Fireflies,
) -> Mapping[Identifier, Expr]:
    """Dims fireflies to the fourth brightest covered pixel two away, then denoises under the guides. The tip of a leaf or a letter, with fewer around it, keeps its light.

    Args:
        image: Noisy picture.
        level: Its luminance.
        albedo: Surface color.
        normal: Surface direction.
        settings: Settings of the filter.
        fireflies: Settings of the firefly removal.

    Returns:
        The denoised picture, empty where it was, and the picture without fireflies as `noisy`.
    """
    rank, dark = 4, 0.0001
    alpha = image["Alpha"]
    shown = where(alpha > 0.0, level / alpha, -1.0)
    fourth, valid = ranked(shown, RING, rank)
    marked = (shown > fourth * fireflies.threshold) * (1.0 - (shown < dark)) * (1.0 - (fourth < 0.0)) * (1.0 - (valid < float(rank)))
    clean = switch(fireflies.use, image, mix(1.0, image, where(marked, fourth / shown, 1.0), blend="MULTIPLY"))
    color = menu_switch(settings.guides, {DenoisingGuides.NONE: NEUTRAL[0], DenoisingGuides.ALBEDO: albedo, DenoisingGuides.ALBEDO_AND_NORMAL: albedo})
    direction = switch(color.at(MenuItem.of(DenoisingGuides.ALBEDO_AND_NORMAL).name), NEUTRAL[1], normal)
    smooth = denoised(clean, albedo=color, normal=direction, hdr=settings.hdr, prefilter=settings.prefilter, quality=settings.quality)
    return {"color": set_alpha(smooth, (alpha + vector_math("LENGTH", image)) > 0.0, mask=True), "noisy": clean}


def guide_passes(render: Expr, outputs: Mapping[str, str], family: Family | None = None) -> tuple[Input[tuple[float, float, float, float]], Input[tuple[float, float, float]]]:
    """Returns the albedo and normal guides the engine rendered, neutral ones where it rendered none."""
    albedo, normal = denoising_guides(outputs, family)
    return (render.at(albedo, bpy.types.NodeSocketColor) if albedo is not None else NEUTRAL[0], render.at(normal, bpy.types.NodeSocketVector) if normal is not None else NEUTRAL[1])


# --- [COMPOSITION] ----------------------------------------------------------------------

denoise: Final = CompositorEffect(
    Denoise,
    category="Filter",
    main=(Denoise.fireflies, Fireflies.threshold),
    scale=EffectScale.FINE,
    synonyms=("noise reduction", "oidn", "fireflies", "grain removal", "clean", "spatial denoise"),
    holds=Holds(scene=Snapshot.of(bpy.types.Scene, {"cycles.use_denoising": False})),
)
sharpen: Final = CompositorEffect(Sharpen, category="Filter", scale=EffectScale.FINE, synonyms=("sharpness", "unsharp mask", "crisp", "detail", "clarity", "laplace"), derives=(UNDER_EXPOSURE,))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Denoise", "DenoisingGuides", "DenoisingTarget", "Sharpen", "denoise", "sharpen"]
