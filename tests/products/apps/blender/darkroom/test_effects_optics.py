"""Darkroom optics and their rendered effects."""

import bpy
from expression import NOTHING, Some
from msgspec.structs import replace
import numpy
import OpenImageIO
import PyOpenColorIO
import pytest

from rasm.addons.lifecycle.identity import Identity
from rasm.blender_host.compositing import EffectPlacement, PreviewSampler
from rasm.blender_host.pixels import assert_pixels_close
from rasm.blender_host.plugin import Extension
from rasm.compositing.effects.inputs import entered
from rasm.compositing.effects.records import Entry
from rasm.compositing.effects.registration import SceneEffects
from rasm.compositing.operations.emission import Emission
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.writes import assigned
from rasm.rasters.geometry.frames import Raster, Rectangle
from rasm.rasters.sampling.integration import Population
from rasm.records.faults import Reason
from rasm.render_sessions.previews.rig import CameraPose
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_spatial_denoise_suppresses_isolated_firefly_and_sharpen_gates_halo_by_later_gain(
    extension: Extension, identity: Identity, offered: SceneEffects, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler
) -> None:
    """`SpatialDenoise` suppresses an isolated bright spike on a 5x5 Chebyshev ring and holds `cycles.use_denoising=False`; `Sharpen` boosts edges, and attenuates under raised `LATER` gain."""
    detail_mod = extension.module("effects.optics.detail")
    exposure_mod = extension.module("effects.grade.exposure")

    settled(assigned(camera_scene, {("render", "engine"): "CYCLES", ("cycles", "use_denoising"): True}))
    denoise_entry = place_effect(camera_scene, detail_mod.spatial_denoise, values={"fireflies": True, "fireflies_threshold": 2.0, "frame_guides": "None"})
    assert camera_scene.path_resolve("cycles.use_denoising") is False

    spiked = numpy.full((16, 16, 4), (0.2, 0.2, 0.2, 1.0), dtype=numpy.float32)
    spiked[8, 8, :3] = 50.0
    cleaned = sampler((denoise_entry,), spiked)
    assert float(cleaned[8, 8, 0]) < 1.0
    assert_pixels_close(cleaned[2, 2, :3], numpy.array((0.2, 0.2, 0.2), dtype=numpy.float32), rtol=0.0, atol=5e-2, label="denoise-uniform-region")

    settled(offered.removed(identity, camera_scene, denoise_entry.name))
    assert camera_scene.path_resolve("cycles.use_denoising") is True

    step = numpy.full((12, 12, 4), (0.1, 0.1, 0.1, 1.0), dtype=numpy.float32)
    step[:, 6:, :3] = 0.9
    sharp_unattenuated = place_effect(camera_scene, detail_mod.sharpen, values={"sharpness": 1.0, exposure_mod.LATER.key: 1.0})
    sharp_gated = place_effect(camera_scene, detail_mod.sharpen, values={"sharpness": 1.0, exposure_mod.LATER.key: 16.0})

    flat = numpy.full((12, 12, 4), (0.3, 0.3, 0.3, 1.0), dtype=numpy.float32)
    assert_pixels_close(sampler((sharp_unattenuated,), flat), flat, rtol=0.0, atol=1e-4, label="sharpen-flat-identity")

    out_open = sampler((sharp_unattenuated,), step)
    out_gated = sampler((sharp_gated,), step)
    overshoot_open = float(out_open[6, 6, 0] - step[6, 6, 0])
    overshoot_gated = float(out_gated[6, 6, 0] - step[6, 6, 0])
    assert overshoot_open > 0.05
    assert overshoot_gated < overshoot_open


def test_star_glare_spreads_highlights_beyond_the_source(extension: Extension, identity: Identity, offered: SceneEffects, camera_scene: bpy.types.Scene, sampler: PreviewSampler) -> None:
    """Star glare adds diffraction around a bright source and leaves subthreshold input unchanged."""
    effect = extension.module("effects.optics.glare").star_glare
    frames = extension.module(Raster.__module__)
    raster = frames.Raster(bounds=frames.Region(), shape=(32, 32))
    camera_scene.render.resolution_y, camera_scene.render.resolution_x = raster.shape
    pupil = replace(effect.record().pupil, core=0.1)
    record = extension.vendored(Entry)(effect.record(pupil=pupil))
    entry = settled(offered.placed(identity, camera_scene, effect, record, rasters=Some((raster, raster))))

    plate = numpy.full((*raster.shape, 4), (0.0, 0.0, 0.0, 1.0), dtype=numpy.float32)
    plate[15, 12, :3] = (0.4, 0.3, 0.2)
    assert_pixels_close(sampler((entry,), plate), plate, atol=1e-4, label="star-glare-below-threshold")
    plate[15, 12, :3] *= 32.0
    spread = sampler((entry,), plate)
    assert float(spread[13:18, 10:15, :3].sum() - spread[15, 12, :3].sum()) > 0.01


def test_aperture_psf_spreads_light_and_separates_chromatic_channels(extension: Extension, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler) -> None:
    """An open aperture spreads an impulse. Chromatic shift separates channels, and a closed aperture passes the input."""
    lens_mod = extension.module("effects.optics.lens")
    aperture = lens_mod.aperture_psf.record().aperture
    camera_scene.render.resolution_y = camera_scene.render.resolution_x = 16
    impulse = numpy.full((16, 16, 4), (0.0, 0.0, 0.0, 1.0), dtype=numpy.float32)
    impulse[8, 8, :3] = 10.0

    psf_achromatic = place_effect(camera_scene, lens_mod.aperture_psf, record=lens_mod.aperture_psf.record(aperture=replace(aperture, blades=6), radius=0.15, chromatic_shift=0.0))
    blurred_achromatic = sampler((psf_achromatic,), impulse)
    assert float(blurred_achromatic[8, 8, 0]) < float(impulse[8, 8, 0])
    assert float(blurred_achromatic[8, 9, 0]) > 0.0
    numpy.testing.assert_allclose(blurred_achromatic[..., :3].sum(axis=(0, 1)), (10.0, 10.0, 10.0), atol=2e-3)
    assert_pixels_close(blurred_achromatic[..., 0], blurred_achromatic[..., 2], rtol=0.0, atol=1e-4, label="aperture-psf-achromatic-equal-rgb")

    psf_chromatic = place_effect(camera_scene, lens_mod.aperture_psf, record=lens_mod.aperture_psf.record(aperture=replace(aperture, blades=6), radius=0.15, chromatic_shift=0.35))
    blurred_chromatic = sampler((psf_chromatic,), impulse)
    assert not numpy.allclose(blurred_chromatic[..., 0], blurred_chromatic[..., 2], atol=1e-3)

    psf_closed = place_effect(camera_scene, lens_mod.aperture_psf, record=lens_mod.aperture_psf.record(aperture=replace(aperture, obstruction=1.0), radius=0.15))
    assert_pixels_close(sampler((psf_closed,), impulse), impulse, rtol=0.0, atol=1e-4, label="aperture-psf-closed-identity")


def test_lens_effects_cover_defocus_camera_iris_distortion_aberration_and_vignette(
    extension: Extension, identity: Identity, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler
) -> None:
    """`Defocus` copies camera iris and refuses `fstop <= 0`; `Distortion` is identity at 0; `Aberration` preserves constant radiance; `Vignette` applies `cos^4`, elliptical/box outlines, roundness, amount, and highlight protection."""
    inputs = extension.module(entered.__module__)

    lens_mod = extension.module("effects.optics.lens")

    camera = camera_scene.camera
    assert camera is not None
    cam_data = camera.data
    assert isinstance(cam_data, bpy.types.Camera)
    dof = cam_data.dof
    dof.use_dof = True
    dof.aperture_fstop = 4.0
    dof.aperture_blades = 7

    defocus_entry = place_effect(camera_scene, lens_mod.defocus)
    assert not dof.use_dof

    match_iris = lens_mod.defocus.registers[0].key
    assert settled(call_operator(identity.name(bpy.types.Operator, match_iris), {"name": defocus_entry.name})) == {"FINISHED"}
    values = inputs.valued(settled(inputs.captured(identity, defocus_entry)))
    assert values["depth_of_field_f_stop"] == pytest.approx(4.0, abs=1e-5)

    dof.aperture_fstop = 0.0
    closed = refused(call_operator(identity.name(bpy.types.Operator, match_iris), {"name": defocus_entry.name}), BlenderReason.REFUSED, cause=RuntimeError)
    assert any(word in str(closed[0].cause) for word in ("f_stop", "positive"))

    grad = numpy.full((16, 16, 4), (0.0, 0.0, 0.3, 1.0), dtype=numpy.float32)
    grad[..., 0] = numpy.linspace(0.1, 0.9, 16, dtype=numpy.float32)[None, :]
    grad[..., 1] = numpy.linspace(0.2, 0.8, 16, dtype=numpy.float32)[:, None]

    dist_zero = place_effect(camera_scene, lens_mod.distortion, values={"distortion": 0.0})
    assert_pixels_close(sampler((dist_zero,), grad)[2:-2, 2:-2], grad[2:-2, 2:-2], rtol=0.0, atol=2e-3, label="distortion-zero-identity")

    uniform = numpy.full((12, 12, 4), (0.35, 0.25, 0.15, 1.0), dtype=numpy.float32)
    aberration_entry = place_effect(camera_scene, lens_mod.aberration, values={"dispersion": 0.05, "axial": 0.0})
    assert_pixels_close(sampler((aberration_entry,), uniform), uniform, rtol=0.0, atol=2e-3, label="aberration-constant-field")

    vignette_entry = place_effect(camera_scene, lens_mod.vignette, values={"falloff": "Natural"})
    vig_out = sampler((vignette_entry,), uniform, alpha=True, viewpoint=extension.vendored(CameraPose).FRONT)
    assert float(vig_out[6, 6, 0]) > float(vig_out[0, 0, 0])
    assert_pixels_close(vig_out[..., 3], uniform[..., 3], rtol=0.0, atol=1e-5, label="vignette-alpha")

    shaped_entry = place_effect(camera_scene, lens_mod.vignette, values={"falloff": "Shaped", "shaped_outline": "Ellipse", "shaped_feather": 0.4})
    shaped_out = sampler((shaped_entry,), uniform)
    assert float(shaped_out[6, 6, 0]) > float(shaped_out[0, 0, 0])

    zero_amount = place_effect(camera_scene, lens_mod.vignette, values={"falloff": "Shaped", "shaped_outline": "Ellipse", "shaped_size": (0.4, 0.4), "amount": 0.0})
    assert_pixels_close(sampler((zero_amount,), uniform), uniform, rtol=0.0, atol=1e-4, label="vignette-zero-amount-identity")

    bright = numpy.full((12, 12, 4), (2.0, 2.0, 2.0, 1.0), dtype=numpy.float32)
    unprotected = place_effect(
        camera_scene, lens_mod.vignette, values={"falloff": "Shaped", "shaped_outline": "Ellipse", "shaped_size": (0.4, 0.4), "shaped_feather": 0.3, "amount": 0.8, "highlights": 0.0}
    )
    protected = place_effect(
        camera_scene, lens_mod.vignette, values={"falloff": "Shaped", "shaped_outline": "Ellipse", "shaped_size": (0.4, 0.4), "shaped_feather": 0.3, "amount": 0.8, "highlights": 0.7}
    )
    assert float(sampler((protected,), bright)[0, 0, 0]) > float(sampler((unprotected,), bright)[0, 0, 0])


def test_transform_refuses_nonconvex_corner_pin_and_orthographic_tilt(
    extension: Extension, identity: Identity, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler
) -> None:
    """Transform refuses crossed corner pins and perspective tilt on an orthographic camera."""
    inputs = extension.module(entered.__module__)

    warps_mod = extension.module("effects.optics.warps")
    transform_entry = place_effect(camera_scene, warps_mod.transform)

    uniform = numpy.full((12, 16, 4), (0.2, 0.4, 0.6, 1.0), dtype=numpy.float32)
    uniform[4:7, 9:11, :3] = (0.7, 0.1, 0.3)
    assert_pixels_close(sampler((transform_entry,), uniform), uniform, rtol=0.0, atol=2e-3, label="transform-identity")

    settled(
        inputs.entered(
            identity,
            transform_entry,
            {"corner_pin": True, "corner_pin_top_left": (0.0, 1.0), "corner_pin_top_right": (1.0, 0.0), "corner_pin_bottom_right": (1.0, 1.0), "corner_pin_bottom_left": (0.0, 0.0)},
        )
    )
    refused(warps_mod.transform.checked(identity, camera_scene, Some(transform_entry)), extension.vendored(Reason).OUTSIDE)

    settled(inputs.entered(identity, transform_entry, {"corner_pin": False, "perspective_heading": 0.25}))
    camera = camera_scene.camera
    assert camera is not None
    cam_data = camera.data
    assert isinstance(cam_data, bpy.types.Camera)
    cam_data.type = "ORTHO"
    refused(warps_mod.transform.checked(identity, camera_scene, Some(transform_entry)), extension.vendored(Reason).UNMET)
    cam_data.type = "PERSP"
    settled(warps_mod.transform.checked(identity, camera_scene, Some(transform_entry)))


def test_flares_and_media_refuse_invalid_sources_and_cameras_and_emit_nonnegative_light(
    extension: Extension, identity: Identity, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler
) -> None:
    """`LensFlare`/`LightRays` refuse unbound `OBJECT` sources and `DIRECTION` on `ORTHO` cameras with `UNMET`; `Atmosphere` refuses `PANO`; `DepthFog` requests depth and evaluates cleanly; `LensFlare` and `NoiseField` modulate radiance."""
    inputs = extension.module(entered.__module__)

    flares_mod = extension.module("effects.optics.flares")
    media_mod = extension.module("effects.optics.media")

    flare_entry = place_effect(camera_scene, flares_mod.lens_flare)
    settled(inputs.entered(identity, flare_entry, {"source_kind": "Object"}))
    refused(flares_mod.lens_flare.checked(identity, camera_scene, Some(flare_entry)), extension.vendored(Reason).UNMET)

    camera = camera_scene.camera
    assert camera is not None
    cam_data = camera.data
    assert isinstance(cam_data, bpy.types.Camera)
    cam_data.type = "ORTHO"
    target = bpy.data.objects.new("SunDummy", None)
    camera_scene.collection.objects.link(target)
    settled(inputs.entered(identity, flare_entry, {"source_object": target, "source_reading": "Direction"}))
    refused(flares_mod.lens_flare.checked(identity, camera_scene, Some(flare_entry)), extension.vendored(Reason).UNMET)

    cam_data.type = "PANO"
    refused(media_mod.atmosphere.checked(identity, camera_scene, NOTHING), extension.vendored(Reason).UNMET)
    cam_data.type = "PERSP"
    settled(media_mod.atmosphere.checked(identity, camera_scene, NOTHING))

    settled(inputs.entered(identity, flare_entry, {"source_kind": "Frame Position", "source_position": (0.5, 0.5)}))
    dark_plane = numpy.full((16, 16, 4), (0.05, 0.05, 0.05, 1.0), dtype=numpy.float32)
    flared = sampler((flare_entry,), dark_plane)
    assert float(flared[8, 8, 0]) > float(dark_plane[8, 8, 0])
    assert float(flared[..., :3].min()) >= float(dark_plane[..., :3].min()) - 1e-4

    field_entry = place_effect(camera_scene, media_mod.noise_field)
    field_out = sampler((field_entry,), dark_plane)
    assert not numpy.allclose(field_out[..., :3], dark_plane[..., :3], atol=1e-4)

    fog_entry = place_effect(camera_scene, media_mod.depth_fog, values={"density": 0.0, "start": 0.0})
    fog_zero = sampler((fog_entry,), dark_plane)
    assert_pixels_close(fog_zero, dark_plane, rtol=0.0, atol=1e-4, label="depth-fog-zero-density-identity")


def test_particles_cpu_prepared_early_out_and_emissive_energy_conservation(extension: Extension, identity: Identity, ocio_config: PyOpenColorIO.Config) -> None:
    """`Particles.applied` short-circuits unchanged with zero standard error at `density == 0` or `obstruction == 1`, and deposits deterministic positive energy when emissive."""
    integration = extension.module(Population.__module__)

    particles_mod = extension.module("effects.optics.particles")
    emission = extension.module(Emission.__module__)
    linear_rgb = lambda req, tones: emission.spectrum(identity, req, tones, ocio_config)

    base = numpy.full((16, 16, 4), (0.1, 0.1, 0.1, 1.0), dtype=numpy.float32)
    base[2:8, 4:11, 3] = 0.4
    buf = OpenImageIO.ImageBuf(base)
    bounds = extension.vendored(Rectangle)()
    precision = integration.Precision(power=2, replicates=2)

    empty_cases = (
        particles_mod.particles.record(population=integration.Population(density=0.0)),
        particles_mod.particles.record(iris=replace(particles_mod.particles.record().iris, obstruction=1.0)),
        particles_mod.particles.record(coverage=None, emission=None),
    )
    assert all(
        estimate.value is buf and float(numpy.max(estimate.standard_error)) == 0.0
        for record in empty_cases
        for estimate in (settled(record.applied(identity, buf, bounds, frame=1.0, rate=24.0, shutter=(-0.25, 0.25), precision=precision, linear_rgb=linear_rgb)),)
    )

    lit = particles_mod.particles.record(
        population=integration.Population(spacing=0.25, density=1.0, size=0.5, spread=0.0),
        coverage=None,
        emission=emission.Emission(spectrum=emission.Tint(start=(1.0, 0.5, 0.25, 1.0), end=(1.0, 0.5, 0.25, 1.0)), intensity=1.0),
        layers=1,
        depth=1.0,
        seed=7,
    )
    first = settled(lit.applied(identity, buf, bounds, frame=1.0, rate=24.0, shutter=(0.0, 0.0), precision=precision, linear_rgb=linear_rgb))
    second = settled(lit.applied(identity, buf, bounds, frame=1.0, rate=24.0, shutter=(0.0, 0.0), precision=precision, linear_rgb=linear_rgb))
    first_px, second_px = (numpy.asarray(result.value.get_pixels(OpenImageIO.FLOAT)) for result in (first, second))

    assert numpy.array_equal(first_px, second_px)
    added = first_px[..., :3] - base[..., :3]
    assert float(added[..., 0].sum()) > 0.0
    assert_pixels_close(added[..., 1], added[..., 0] * 0.5, atol=1e-6, label="emission-green")
    assert_pixels_close(added[..., 2], added[..., 0] * 0.25, atol=1e-6, label="emission-blue")
    assert_pixels_close(first_px[..., 3], base[..., 3], rtol=0.0, atol=1e-6, label="emissive-particles-alpha")
