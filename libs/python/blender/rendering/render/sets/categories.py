"""Render settings by the job they do, for render sets to share, lock and keep presets of."""

from typing import Final

import bpy
from cycles.presets import AddPresetIntegrator, AddPresetPerformance, AddPresetSampling, AddPresetViewportSampling

from rasm.render.resolution.regions import Framing
from rasm.render.sets.members import Category

# --- [COMPOSITION] ----------------------------------------------------------------------

_MEMBERS: Final = tuple(prop.identifier for prop in bpy.types.RenderSettings.bl_rna.properties)
CATEGORIES: Final[tuple[Category, ...]] = tuple(
    Category(key=key, settings=settings)
    for key, settings in {
        "sampling": (
            "render.engine",
            "cycles.device",
            *AddPresetSampling.preset_values,
            *AddPresetViewportSampling.preset_values,
            "cycles.denoising_use_gpu",
            "cycles.preview_denoising_use_gpu",
            "eevee",
        ),
        "light_paths": (*AddPresetIntegrator.preset_values, "cycles.sample_clamp_direct", "cycles.sample_clamp_indirect"),
        "simplify": (
            "render.use_simplify",
            "render.simplify_subdivision_render",
            "render.simplify_child_particles_render",
            "render.simplify_volumes",
            "cycles.dicing_rate",
            "cycles.preview_dicing_rate",
            "cycles.offscreen_dicing_scale",
            "cycles.max_subdivisions",
        ),
        "motion_blur": tuple(f"render.{name}" for name in _MEMBERS if "motion_blur" in name),
        "film": (
            "render.film_transparent",
            "render.filter_size",
            "cycles.film_exposure",
            "cycles.film_transparent_glass",
            "cycles.film_transparent_roughness",
            "cycles.pixel_filter_type",
            "cycles.filter_width",
        ),
        "performance": (
            *AddPresetPerformance.preset_values,
            "cycles.use_auto_tile",
            *(f"render.{name}" for name in _MEMBERS if name.startswith("compositor_") and not name.startswith("compositor_proxy_")),
        ),
        "color_management": ("display_settings", "view_settings", "sequencer_colorspace_settings"),
        "resolution": tuple(f"render.{name}" for name in Framing.native),
        "output_format": ("render.image_settings",),
    }.items()
)
"""Every category in the order a render sets panel lists them. An extension that shares fewer passes those it wants."""

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CATEGORIES"]
