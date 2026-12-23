"""Darkroom effect order, scene-linear boundary, and compositor services."""

from typing import Final

from bl_ui.properties_compositor import SCENE_PT_compositor_effects
from bl_ui.space_node import NODE_HT_header
from expression import Some
import msgspec

from rasm.addons.registration.declarations import Declaration
from rasm.compositing.effects.entries import Enabled, Pinned, StackEnd
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.order import Phase, StageBorder
from rasm.compositing.effects.registration import SceneEffects
from rasm.compositing.render_layers.routing import RoutingRow
from rasm.compositing.sequencer.strips import Strips
from rasm.compositing.stacks.layers import PINNED
from rasm.compositing.stacks.registration import LayerStacks
from rasm.editors.elements.panels import Beside, Panel, Sidebar
from rasm.render_sessions.editors.effects import EntryEditor
from rasm.render_sessions.editors.layer_stack import LayerStackEditor
from rasm.render_sessions.previews.runtime import PreviewScene
from rasm.render_sessions.setups.locks import ENTRY_LOCKS, EntryLocks
from rasm.render_sessions.staging.render import StagedRender
from rasm.render_sessions.thumbnails.preview import NodePreview
from rasm.render_sessions.tiles.previews import EffectTiles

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

# --- [VALUES] ---------------------------------------------------------------------------

CATEGORY: Final = "Darkroom"

# --- [TYPES] ----------------------------------------------------------------------------


class EffectChain(msgspec.Struct, frozen=True, kw_only=True):
    """Effect catalog and its registered services."""

    rows: SceneEffects
    render: StagedRender
    tiles: EffectTiles
    stacks: LayerStacks
    stack_editor: LayerStackEditor
    editor: EntryEditor
    declarations: tuple[Declaration, ...]


# --- [COMPOSITION] ----------------------------------------------------------------------


def composed(leading: tuple[Phase, ...], trailing: tuple[Phase, ...], closing: CompositorEffect, /) -> EffectChain:
    """Registers placement, stacks, staging, and previews against one phase order."""
    before, after = (frozenset(effect.kind for phase in phases for rank in phase.ranked for effect in rank) for phases in (leading, trailing))
    rows = SceneEffects(
        phases=(*leading, *trailing),
        pinned=(PINNED, Pinned(ownership=RoutingRow.ownership, edge=StackEnd.TAIL, enables=frozenset({Enabled.RENDER}))),
        borders=(StageBorder(leading=before, trailing=after, description="Scene-linear effects stay ahead of image formation"),),
    )

    stacks = LayerStacks(rows=rows, filtering=Some(filtering))
    stack_service = Some(stacks.bound)
    render = StagedRender(rows=rows, stacks=stack_service)
    tiles = EffectTiles(rows=rows, closing=Some(closing), preview=PreviewScene(render=render), stacks=stack_service)
    stack_editor = LayerStackEditor(stacks=stacks, before=Some(closing), looks=looks, view=formed_view, tile=Some(tiles.icon))
    editor = EntryEditor(rows=rows, header=(ENTRY_LOCKS.row(()),), leading=(tiles,), trailing=(EntryLocks(),))
    nodes = NodePreview()
    return EffectChain(
        rows=rows,
        render=render,
        tiles=tiles,
        stacks=stacks,
        stack_editor=stack_editor,
        editor=editor,
        declarations=(
            rows,
            stacks,
            stack_editor,
            render,
            tiles,
            Strips(rows=rows),
            nodes,
            editor,
            Panel(section=stack_editor.section(), at=Beside(SCENE_PT_compositor_effects)),
            Panel(section=nodes.section(), at=Sidebar(space=NODE_HT_header.bl_space_type, category=CATEGORY, icon="IMAGE_DATA"), condition=Some(nodes.condition)),
        ),
    )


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
