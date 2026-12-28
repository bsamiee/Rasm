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
from rasm.compositing.panels.effects import EntryEditor
from rasm.compositing.panels.layer_stack import LayerStackEditor
from rasm.compositing.preparation.render import StagedRender
from rasm.compositing.previews.effects import EffectTiles
from rasm.compositing.sequencer.strips import Strips
from rasm.compositing.stacks.layers import PINNED
from rasm.compositing.stacks.registration import LayerStacks
from rasm.editors.elements.panels import Beside, Panel, Sidebar
from rasm.render.files.routing import RoutingRow
from rasm.render.node_previews.controls import NodePreview
from rasm.render.previews.scene import PreviewScene
from rasm.render.sets.locks import ENTRY_LOCKS, EntryLocks

from .color.stock import looks
from .effects.finish.ascii_art import ascii_art
from .effects.finish.dither import dither
from .effects.finish.film_damage import film_damage
from .effects.finish.halftone import halftone
from .effects.finish.instruments import difference, exposure_contours, matte_view
from .effects.finish.kuwahara import kuwahara
from .effects.finish.outline import outline
from .effects.finish.pixel_sort import pixel_sort
from .effects.finish.pixelate import pixelate
from .effects.finish.posterize import gradient_map, posterize
from .effects.finish.video import analog_damage, digital_glitch, jpeg_damage
from .effects.formation.display import formed_view, peak_mapping, view_transform
from .effects.formation.film import film_stock
from .effects.formation.tone import neutral, photoreceptor, tone_curve, tony
from .effects.grade.channel_mixer import channel_mixer
from .effects.grade.colorspace import convert_colorspace
from .effects.grade.curves import curves, hue_curves
from .effects.grade.exposure import exposure, flicker, levels
from .effects.grade.gamut_compression import gamut_compression
from .effects.grade.grain import grain
from .effects.grade.local_exposure import local_exposure
from .effects.grade.luts import cdl, lookup
from .effects.grade.primary import primary_grade
from .effects.grade.saturation import saturation
from .effects.grade.tonal_zones import tonal_zones
from .effects.grade.white_balance import white_balance
from .effects.optics.detail import denoise, filtering, sharpen
from .effects.optics.displacement import displacement
from .effects.optics.flares import lens_flare, light_rays
from .effects.optics.fog import fog
from .effects.optics.fractal_noise import fractal_noise
from .effects.optics.glare import aperture_diffraction, bloom, ghosts, glare, streaks
from .effects.optics.halation import halation
from .effects.optics.lens import chromatic_aberration, defocus, lens_distortion, vignette
from .effects.optics.light_leak import light_leak
from .effects.optics.particles import particles
from .effects.optics.projections import kaleidoscope, panorama, polar_coordinates, tile
from .effects.optics.shapes import shapes
from .effects.optics.warps import transform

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


tones: Final = (tone_curve, tony, neutral, photoreceptor, film_stock)
effect_chain: Final = composed(
    (
        Phase(
            key="optics",
            members=(
                denoise,
                fog,
                defocus,
                fractal_noise,
                particles,
                shapes,
                light_rays,
                lens_flare,
                displacement,
                transform,
                kaleidoscope,
                tile,
                polar_coordinates,
                panorama,
                lens_distortion,
                chromatic_aberration,
                sharpen,
                bloom,
                glare,
                streaks,
                aperture_diffraction,
                ghosts,
                vignette,
                halation,
                light_leak,
            ),
        ),
        Phase(
            key="grade",
            members=(
                channel_mixer,
                convert_colorspace,
                gamut_compression,
                exposure,
                flicker,
                white_balance,
                levels,
                primary_grade,
                (cdl,),
                tonal_zones,
                curves,
                saturation,
                hue_curves,
                local_exposure,
                lookup,
                grain,
            ),
        ),
    ),
    (
        Phase(key="formation", members=(tones, (view_transform,), (peak_mapping,))),
        Phase(
            key="finish",
            members=(
                pixelate,
                kuwahara,
                posterize,
                gradient_map,
                halftone,
                ascii_art,
                pixel_sort,
                outline,
                film_damage,
                jpeg_damage,
                digital_glitch,
                analog_damage,
                (dither,),
                (exposure_contours, matte_view, difference),
            ),
        ),
    ),
    view_transform,
)
