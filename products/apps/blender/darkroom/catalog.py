"""Darkroom effect catalog: optics, grade, formation, and finish phases, the scene-linear stage border, and immutable `EffectChain`."""

from collections.abc import Callable, Mapping
from functools import cached_property
from typing import Final

from bl_ui.properties_compositor import SCENE_PT_compositor_effects
import bpy
from expression import Option, Some
import msgspec

from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.data.lifecycle.registration import Declaration
from rasm.blender.render.compositor.catalog import OfferedEffects
from rasm.blender.render.compositor.effects import CompositorEffect, Enabled, Phase, Pinned, StackEnd, StageBorder
from rasm.blender.render.compositor.recipes import Valued
from rasm.blender.render.compositor.stacks import LayerStack, LayerStackExtension, LayerStackService, PINNED, TermFiltering
from rasm.blender.render.compositor.workspace import EntryEditor, Strips
from rasm.blender.render.layers.routing import RoutingRow
from rasm.blender.render.previews.runtime import PreviewScene
from rasm.blender.render.previews.tiles import EffectTiles, EntryTile, NodePreview, Tiled
from rasm.blender.render.sessions.sets import ENTRY_LOCKS, EntryLocks, WHOLE
from rasm.blender.render.sessions.staging import StagedRender
from rasm.blender.ui.elements.panels import Beside, Panel, Sidebar
from rasm.imaging.color.processors import DisplayView
from rasm.records import Outcome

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


class EffectChain(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Immutable offered effects, closing formation, stock looks, term filtering, and formed view, deriving staged render, preview tiles, layer stacks, and active entry editor without forward-reference lambdas."""

    rows: OfferedEffects
    closing: CompositorEffect
    looks: Mapping[str, Valued[LayerStack]]
    filtering: TermFiltering
    view: Callable[[Identity, bpy.types.Scene], Outcome[Option[DisplayView]]]

    @cached_property
    def render(self) -> StagedRender:
        """Staged render through each entry's CPU step and its layer stacks."""
        return StagedRender(rows=self.rows, stacks=Some(self.bound))

    @cached_property
    def tiles(self) -> EffectTiles:
        """Effect preview tiles over the render proxy, formation closing each tile."""
        return EffectTiles(rows=self.rows, closing=Some(self.closing), preview=PreviewScene(render=self.render), stacks=Some(self.bound))

    @cached_property
    def stacks(self) -> LayerStackExtension:
        """Layer stacks of the effects ahead of formation, the stock looks their presets, each look tiled."""
        return LayerStackExtension(rows=self.rows, before=Some(self.closing), looks=self.looks, filtering=Some(self.filtering), view=self.view, tile=Some(self.tiled))

    @cached_property
    def editor(self) -> EntryEditor:
        """Editor of the active entry under its whole-entry lock, its tile leading and its locks trailing."""
        return EntryEditor(rows=self.rows, header=(ENTRY_LOCKS.row(WHOLE),), leading=(EntryTile(tiles=self.tiles),), trailing=(EntryLocks(),))

    @cached_property
    def nodes(self) -> NodePreview:
        """Node previews of the compositor editor."""
        return NodePreview()

    def bound(self, identity: Identity, /) -> Outcome[LayerStackService]:
        """Binds the layer stack service the render and tiles read."""
        return self.stacks.bound(identity)

    def tiled(self, identity: Identity, scene: bpy.types.Scene, slot: str, record: Tiled, /) -> Option[int]:
        """Icon of a look or entry tile."""
        return self.tiles.icon(identity, scene, slot, record)

    @property
    def declarations(self) -> tuple[Declaration, ...]:
        """Registration rows of the chain, its services, strip placement, and panels."""
        return (
            self.rows,
            self.stacks,
            self.render,
            self.tiles,
            Strips(rows=self.rows),
            self.nodes,
            self.editor,
            Panel(section=self.stacks.section(), at=Beside(SCENE_PT_compositor_effects)),
            Panel(section=self.nodes.section(), at=Sidebar(space="NODE_EDITOR", category="Darkroom", icon=Some("IMAGE_DATA")), condition=Some(self.nodes.condition)),
        )


# --- [COMPOSITION] ----------------------------------------------------------------------

tones: Final = (tone_curve, hable, tony, neutral, photoreceptor, film)
diagnostics: Final = (contours, isolation, difference)
scene_linear: Final = (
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
)
display_referred: Final = (
    Phase(key="formation", members=(tones, (formation,), (peak_mapping,))),
    Phase(key="finish", members=(pixelation, palette, pattern, edges, geometry_outline, damage, emulation, (dither,), diagnostics)),
)
chain: Final = OfferedEffects(
    phases=(*scene_linear, *display_referred),
    pinned=(PINNED, Pinned(ownership=RoutingRow.ownership, edge=StackEnd.TAIL, enables=frozenset({Enabled.RENDER}))),
    borders=(
        StageBorder(
            leading=frozenset(row.kind for phase in scene_linear for rank in phase.ranked for row in rank),
            trailing=frozenset(row.kind for phase in display_referred for rank in phase.ranked for row in rank),
            description="Scene-linear effects stay ahead of image formation",
        ),
    ),
)
effect_chain: Final = EffectChain(rows=chain, closing=formation, looks=looks, filtering=filtering, view=formed_view)
render: Final = effect_chain.render
tiles: Final = effect_chain.tiles
stacks: Final = effect_chain.stacks
entry_editor: Final = effect_chain.editor
rows: Final = effect_chain.declarations

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EffectChain", "chain", "diagnostics", "display_referred", "effect_chain", "entry_editor", "render", "rows", "scene_linear", "stacks", "tiles", "tones"]
