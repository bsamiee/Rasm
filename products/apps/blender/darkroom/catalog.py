"""Darkroom effect catalog: every effect in processing order over the optics, grade, formation, and finish phases between the pinned temporal and pass entries, with the staged render, preview tiles, layer stacks and their looks, strip placement, node previews, and the active entry editor."""

from typing import Final

from bl_ui.properties_compositor import SCENE_PT_compositor_effects
from expression import Some

from rasm.blender.render import (
    EffectTiles,
    Enabled,
    ENTRY_LOCKS,
    EntryEditor,
    EntryLocks,
    EntryTile,
    LayerStackExtension,
    NodePreview,
    OfferedEffects,
    Phase,
    PINNED,
    Pinned,
    PreviewScene,
    RoutingRow,
    StackEnd,
    StagedRender,
    Strips,
    WHOLE,
)
from rasm.blender.ui import Beside, Panel, Sidebar

from .color.stock import looks
from .effects.finish.damage import damage
from .effects.finish.dither import dither
from .effects.finish.edges import edges
from .effects.finish.emulation import emulation
from .effects.finish.patterns import palette, pattern, pixelation
from .effects.formation.display import formation, formed_view, peak_mapping
from .effects.formation.tone import hable, neutral, photoreceptor, tone_curve, tony
from .effects.grade.colorimetry import gamut_compression, primaries, white_balance
from .effects.grade.curves import curves, hue_curves
from .effects.grade.exposure import exposure, flicker, levels, local_exposure
from .effects.grade.grain import grain
from .effects.grade.luts import cdl, lookup
from .effects.grade.primary import primary, saturation, zones
from .effects.optics.detail import filtering, sharpen, spatial_denoise
from .effects.optics.displacement import displacement
from .effects.optics.flares import lens_flare, light_rays
from .effects.optics.glare import bloom, ghosts, glare, halation
from .effects.optics.lens import aberration, defocus, distortion, vignette
from .effects.optics.media import atmosphere, noise_field
from .effects.optics.particles import particles
from .effects.optics.shapes import shapes
from .effects.optics.warps import projection, transform

# --- [COMPOSITION] ----------------------------------------------------------------------

tones: Final = (tone_curve, hable, tony, neutral, photoreceptor)
chain: Final = OfferedEffects(
    phases=(
        Phase(
            key="optics",
            members=(
                spatial_denoise,
                atmosphere,
                defocus,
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
                ghosts,
                vignette,
                halation,
            ),
        ),
        Phase(key="grade", members=(exposure, flicker, grain, white_balance, primaries, gamut_compression, levels, zones, (cdl,), primary, saturation, curves, hue_curves, lookup, local_exposure)),
        Phase(key="formation", members=(tones, (formation,), (peak_mapping,))),
        Phase(key="finish", members=(pixelation, palette, pattern, edges, damage, emulation, (dither,))),
    ),
    pinned=(PINNED, Pinned(ownership=RoutingRow.ownership, edge=StackEnd.TAIL, enables=frozenset({Enabled.RENDER}))),
)
render: Final = StagedRender(rows=chain, stacks=Some(lambda identity: stacks.bound(identity)))  # ruff: ignore[unnecessary-lambda]
tiles: Final = EffectTiles(rows=chain, closing=Some(formation), preview=PreviewScene(render=render), stacks=Some(lambda identity: stacks.bound(identity)))  # ruff: ignore[unnecessary-lambda]
stacks: Final[LayerStackExtension] = LayerStackExtension(rows=chain, before=Some(formation), looks=looks, filtering=Some(filtering), view=formed_view, tile=Some(tiles.icon))
_nodes: Final = NodePreview()
entry_editor: Final = EntryEditor(rows=chain, header=(ENTRY_LOCKS.row(WHOLE),), leading=(EntryTile(tiles=tiles),), trailing=(EntryLocks(),))
rows: Final = (
    chain,
    stacks,
    render,
    tiles,
    Strips(rows=chain),
    _nodes,
    entry_editor,
    Panel(section=stacks.section(), at=Beside(SCENE_PT_compositor_effects)),
    Panel(section=_nodes.section(), at=Sidebar(space="NODE_EDITOR", category="Darkroom", icon=Some("IMAGE_DATA")), condition=Some(_nodes.condition)),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["chain", "entry_editor", "render", "rows", "stacks", "tiles", "tones"]
