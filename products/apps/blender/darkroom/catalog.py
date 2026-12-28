"""Darkroom's effects in the order they process a render."""

from typing import Final

from rasm.compositing.effects.catalog import Phase
from rasm.compositing.registration import EffectChain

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
from .effects.grade.cdl import cdl
from .effects.grade.channel_mixer import channel_mixer
from .effects.grade.colorspace import convert_colorspace
from .effects.grade.curves import curves, hue_curves
from .effects.grade.exposure import exposure, flicker, levels
from .effects.grade.film_grain import film_grain
from .effects.grade.gamut_compression import gamut_compression
from .effects.grade.local_exposure import local_exposure
from .effects.grade.lut import lut
from .effects.grade.primary import primary_grade
from .effects.grade.saturation import saturation
from .effects.grade.sensor_noise import sensor_noise
from .effects.grade.tonal_zones import tonal_zones
from .effects.grade.white_balance import white_balance
from .effects.optics.detail import denoise, filtering, sharpen
from .effects.optics.displacement import bulge, displacement_map, turbulent_displace, twirl, wave_warp
from .effects.optics.flares import lens_flare, light_rays
from .effects.optics.fog import fog
from .effects.optics.fractal_noise import fractal_noise
from .effects.optics.glare import aperture_diffraction, bloom, ghosts, glare, streaks
from .effects.optics.glass import glass, raindrops
from .effects.optics.halation import halation
from .effects.optics.lens import chromatic_aberration, defocus, lens_distortion, vignette
from .effects.optics.light_leak import light_leak
from .effects.optics.particles import particles
from .effects.optics.projections import kaleidoscope, panorama, polar_coordinates, tile
from .effects.optics.shapes import gradient, letterbox, lightning, shape
from .effects.optics.transform import transform

# --- [COMPOSITION] ----------------------------------------------------------------------

tones: Final = (tone_curve, tony, neutral, photoreceptor, film_stock)
effect_chain: Final = EffectChain(
    phases=(
        Phase(
            key="optics",
            members=(
                denoise,
                fog,
                defocus,
                fractal_noise,
                particles,
                gradient,
                shape,
                lightning,
                light_rays,
                lens_flare,
                bulge,
                twirl,
                wave_warp,
                turbulent_displace,
                displacement_map,
                glass,
                raindrops,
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
                cdl,
                tonal_zones,
                curves,
                saturation,
                hue_curves,
                local_exposure,
                lut,
                sensor_noise,
                film_grain,
            ),
        ),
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
                letterbox,
                (dither,),
                (exposure_contours, matte_view, difference),
            ),
        ),
    ),
    closing=view_transform,
    looks=looks,
    view=formed_view,
    filtering=filtering,
)
