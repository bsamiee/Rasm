"""Darkroom's effects in the order they process a render."""

from typing import Final

from rasm.compositing.effects.camera.flares import lens_flare, light_rays
from rasm.compositing.effects.camera.glare import aperture_diffraction, bloom, ghosts, glare, streaks
from rasm.compositing.effects.camera.glass import glass, raindrops
from rasm.compositing.effects.camera.lens import defocus, lens_distortion, vignette
from rasm.compositing.effects.camera.sensor_noise import sensor_noise
from rasm.compositing.effects.catalog import Phase
from rasm.compositing.effects.color.cdl import cdl
from rasm.compositing.effects.color.colorspace import convert_colorspace, gamut_compression, lut
from rasm.compositing.effects.color.curves import curves, hue_curves
from rasm.compositing.effects.color.display import formed_view, peak_mapping, view_transform
from rasm.compositing.effects.color.dither import dither
from rasm.compositing.effects.color.exposure import exposure, flicker, local_exposure
from rasm.compositing.effects.color.posterize import gradient_map, posterize
from rasm.compositing.effects.color.primary import channel_mixer, primary_grade, saturation, tonal_zones, white_balance
from rasm.compositing.effects.color.tone import neutral, photoreceptor, tone_curve, tony
from rasm.compositing.effects.cutout import cutout
from rasm.compositing.effects.drawn import contour_halftone, datamosh, film_burn
from rasm.compositing.effects.film.damage import film_damage, light_leak
from rasm.compositing.effects.film.grain import film_grain
from rasm.compositing.effects.film.halation import halation
from rasm.compositing.effects.film.stocks import film_stock
from rasm.compositing.effects.film.worn import worn_film
from rasm.compositing.effects.filters.detail import denoise, sharpen
from rasm.compositing.effects.filters.outline import outline
from rasm.compositing.effects.fog import fog
from rasm.compositing.effects.halftone import halftone
from rasm.compositing.effects.painting.kuwahara import kuwahara
from rasm.compositing.effects.painting.mosaics import ascii_art, pixelate
from rasm.compositing.effects.particles import particles
from rasm.compositing.effects.patterns.fractal_noise import fractal_noise
from rasm.compositing.effects.patterns.shapes import gradient, letterbox, lightning, shape
from rasm.compositing.effects.video import analog_damage, digital_glitch, jpeg_damage
from rasm.compositing.effects.warping.displacement import bulge, displacement_map, turbulent_displace, twirl, wave_warp
from rasm.compositing.effects.warping.pixel_sort import pixel_sort
from rasm.compositing.effects.warping.projections import kaleidoscope, panorama, polar_coordinates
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
                cutout,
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
                polar_coordinates,
                panorama,
                lens_distortion,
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
                (exposure_contours, matte_view, difference),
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
                contour_halftone,
                ascii_art,
                pixel_sort,
                outline,
                film_damage,
                worn_film,
                film_burn,
                jpeg_damage,
                digital_glitch,
                datamosh,
                analog_damage,
                letterbox,
                (dither,),
            ),
        ),
    ),
    closing=view_transform,
    looks=looks,
    view=formed_view,
)
