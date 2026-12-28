"""Darkroom's effects in the order they process a render."""

from typing import Final

from rasm.compositing.effects.camera.flares import lens_flare, light_rays
from rasm.compositing.effects.camera.glare import aperture_diffraction, bloom, ghosts, glare, streaks
from rasm.compositing.effects.camera.glass import glass, raindrops
from rasm.compositing.effects.camera.lens import chromatic_aberration, defocus, lens_distortion, vignette
from rasm.compositing.effects.camera.sensor_noise import sensor_noise
from rasm.compositing.effects.catalog import Phase
from rasm.compositing.effects.color.cdl import cdl
from rasm.compositing.effects.color.channel_mixer import channel_mixer
from rasm.compositing.effects.color.colorspace import convert_colorspace
from rasm.compositing.effects.color.curves import curves, hue_curves
from rasm.compositing.effects.color.display import formed_view, peak_mapping, view_transform
from rasm.compositing.effects.color.dither import dither
from rasm.compositing.effects.color.exposure import exposure, flicker, levels
from rasm.compositing.effects.color.gamut_compression import gamut_compression
from rasm.compositing.effects.color.lut import lut
from rasm.compositing.effects.color.posterize import gradient_map, posterize
from rasm.compositing.effects.color.primary import primary_grade
from rasm.compositing.effects.color.saturation import saturation
from rasm.compositing.effects.color.tonal_zones import tonal_zones
from rasm.compositing.effects.color.tone import neutral, photoreceptor, tone_curve, tony
from rasm.compositing.effects.color.white_balance import white_balance
from rasm.compositing.effects.film.damage import film_damage
from rasm.compositing.effects.film.grain import film_grain
from rasm.compositing.effects.film.halation import halation
from rasm.compositing.effects.film.light_leak import light_leak
from rasm.compositing.effects.film.stocks import film_stock
from rasm.compositing.effects.filters.detail import denoise, filtering, sharpen
from rasm.compositing.effects.filters.local_exposure import local_exposure
from rasm.compositing.effects.filters.outline import outline
from rasm.compositing.effects.fog import fog
from rasm.compositing.effects.halftone import halftone
from rasm.compositing.effects.painting.ascii_art import ascii_art
from rasm.compositing.effects.painting.kuwahara import kuwahara
from rasm.compositing.effects.painting.pixelate import pixelate
from rasm.compositing.effects.particles import particles
from rasm.compositing.effects.patterns.fractal_noise import fractal_noise
from rasm.compositing.effects.patterns.shapes import gradient, letterbox, lightning, shape
from rasm.compositing.effects.video import analog_damage, digital_glitch, jpeg_damage
from rasm.compositing.effects.warping.displacement import bulge, displacement_map, turbulent_displace, twirl, wave_warp
from rasm.compositing.effects.warping.pixel_sort import pixel_sort
from rasm.compositing.effects.warping.projections import kaleidoscope, panorama, polar_coordinates, tile
from rasm.compositing.effects.warping.transform import transform
from rasm.compositing.registration import EffectChain
from rasm.review.instruments import difference, exposure_contours, matte_view

from .looks.stock import looks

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
