"""Darkroom effect order, scene-linear boundary, and compositor services."""

from typing import Final

from bl_ui.properties_compositor import SCENE_PT_compositor_effects
from bl_ui.space_node import NODE_HT_header
from expression import Some
import msgspec

from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.data.lifecycle.registration import Declaration
from rasm.blender.render.compositor.catalog import OfferedEffects, Phase, StageBorder
from rasm.blender.render.compositor.effects import CompositorEffect
from rasm.blender.render.compositor.entries import Enabled, Pinned, StackEnd
from rasm.blender.render.compositor.layers import PINNED
from rasm.blender.render.compositor.stack_editor import LayerStackExtension
from rasm.blender.render.compositor.stacks import LayerStackService
from rasm.blender.render.compositor.strips import Strips
from rasm.blender.render.compositor.workspace import EntryEditor
from rasm.blender.render.layers.routing import RoutingRow
from rasm.blender.render.previews.runtime import PreviewScene
from rasm.blender.render.previews.thumbnails import NodePreview
from rasm.blender.render.previews.tiles import EffectTiles, EntryTile
from rasm.blender.render.sessions.locks import ENTRY_LOCKS, EntryLocks, WHOLE
from rasm.blender.render.sessions.staging import StagedRender
from rasm.blender.ui.elements.panels import Beside, Panel, Sidebar
from rasm.records.faults import Outcome

from .color.stock import looks
from .effects.finish.damage import damage
from .effects.finish.diagnostics import contours, difference, isolation
from .effects.finish.dither import dither
from .effects.finish.edges import edges, geometry_outline
from .effects.finish.emulation import emulation
from .effects.finish.patterns import palette, pattern, pixelation
from .effects.formation.display import formation, formed_view, peak_mapping
from .effects.formation.tone import film, hable, neutral, photoreceptor, tone_curve, tony
from .effects.grade.colorimetry import gamut_compression, primaries, white_balance
from .effects.grade.curves import curves, hue_curves
from .effects.grade.exposure import exposure, flicker, levels, local_exposure
from .effects.grade.grain import grain
from .effects.grade.luts import cdl, lookup
from .effects.grade.primary import primary, saturation, zones
from .effects.optics.detail import filtering, sharpen, spatial_denoise
from .effects.optics.displacement import displacement
from .effects.optics.flares import lens_flare, light_rays
from .effects.optics.glare import bloom, ghosts, glare, halation, star_glare
from .effects.optics.lens import aberration, aperture_psf, defocus, distortion, vignette
from .effects.optics.media import atmosphere, depth_fog, noise_field
from .effects.optics.particles import particles
from .effects.optics.shapes import shapes
from .effects.optics.warps import projection, transform

# --- [MODELS] ---------------------------------------------------------------------------


class EffectChain(msgspec.Struct, frozen=True, kw_only=True):
    """Effect catalog and its registered services."""

    rows: OfferedEffects
    render: StagedRender
    tiles: EffectTiles
    stacks: LayerStackExtension
    editor: EntryEditor
    declarations: tuple[Declaration, ...]


def composed(leading: tuple[Phase, ...], trailing: tuple[Phase, ...], closing: CompositorEffect, /) -> EffectChain:
    """Registers placement, stacks, staging, and previews against one phase order."""
    before, after = (frozenset(effect.kind for phase in phases for rank in phase.ranked for effect in rank) for phases in (leading, trailing))
    rows = OfferedEffects(
        phases=(*leading, *trailing),
        pinned=(PINNED, Pinned(ownership=RoutingRow.ownership, edge=StackEnd.TAIL, enables=frozenset({Enabled.RENDER}))),
        borders=(StageBorder(leading=before, trailing=after, description="Scene-linear effects stay ahead of image formation"),),
    )

    def bound(identity: Identity) -> Outcome[LayerStackService]:
        return stacks.bound(identity)

    stack_service = Some(bound)
    render = StagedRender(rows=rows, stacks=stack_service)
    tiles = EffectTiles(rows=rows, closing=Some(closing), preview=PreviewScene(render=render), stacks=stack_service)
    stacks = LayerStackExtension(rows=rows, before=Some(closing), looks=looks, filtering=Some(filtering), view=formed_view, tile=Some(tiles.icon))
    editor = EntryEditor(rows=rows, header=(ENTRY_LOCKS.row(WHOLE),), leading=(EntryTile(tiles=tiles),), trailing=(EntryLocks(),))
    nodes = NodePreview()
    return EffectChain(
        rows=rows,
        render=render,
        tiles=tiles,
        stacks=stacks,
        editor=editor,
        declarations=(
            rows,
            stacks,
            render,
            tiles,
            Strips(rows=rows),
            nodes,
            editor,
            Panel(section=stacks.section(), at=Beside(SCENE_PT_compositor_effects)),
            Panel(section=nodes.section(), at=Sidebar(space=NODE_HT_header.bl_space_type, category=CATEGORY, icon="IMAGE_DATA"), condition=Some(nodes.condition)),
        ),
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

CATEGORY: Final = "Darkroom"
tones: Final = (tone_curve, hable, tony, neutral, photoreceptor, film)
effect_chain: Final = composed(
    (
        Phase(
            key="optics",
            members=(
                spatial_denoise,
                atmosphere,
                depth_fog,
                defocus,
                aperture_psf,
                noise_field,
                particles,
                shapes,
                light_rays,
                lens_flare,
                displacement,
                transform,
                projection,
                distortion,
                aberration,
                sharpen,
                bloom,
                glare,
                star_glare,
                ghosts,
                vignette,
                halation,
            ),
        ),
        Phase(key="grade", members=(exposure, flicker, grain, white_balance, primaries, gamut_compression, levels, zones, (cdl,), primary, saturation, curves, hue_curves, lookup, local_exposure)),
    ),
    (
        Phase(key="formation", members=(tones, (formation,), (peak_mapping,))),
        Phase(key="finish", members=(pixelation, palette, pattern, edges, geometry_outline, damage, emulation, (dither,), (contours, isolation, difference))),
    ),
    formation,
)
# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CATEGORY", "effect_chain", "tones"]
