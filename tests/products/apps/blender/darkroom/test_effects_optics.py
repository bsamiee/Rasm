"""Outside-oracle tests for Darkroom optics effects (`bases`, `emission`, `detail`, `lens`, `warps`, `flares`, `media`, `particles`)."""

from collections.abc import Callable
from types import SimpleNamespace

import bpy
from expression import NOTHING, Some
import numpy as np
import numpy.typing as npt
import OpenImageIO
import PyOpenColorIO
import pytest
from rasm_blender_testing.pixels import assert_pixels_close

from rasm_testing import refused, settled

# --- [TYPES] ----------------------------------------------------------------------------

type Sampler = Callable[..., npt.NDArray[np.float32]]

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [BASES_AND_EMISSION]


def test_bases_all_six_cases_and_voronoi_feature_cells_fallback(darkroom: SimpleNamespace) -> None:
    """All 6 `Basis` cases evaluate to finite spatially varying node fields; `Voronoi.feature_cells` maps `DISTANCE_TO_EDGE`/`N_SPHERE_RADIUS` to `F1`/`EUCLIDEAN` while keeping `F2`/`CHEBYCHEV`."""
    bases_mod = darkroom.module("effects.optics.bases")
    kinds = (bases_mod.Perlin, bases_mod.Voronoi, bases_mod.Wave, bases_mod.Gabor, bases_mod.Magic, bases_mod.White)

    chosen = bases_mod.Wave()
    ordered = bases_mod.cased(kinds, chosen)
    assert tuple(type(item) for item in ordered) == kinds
    assert ordered[2] is chosen

    for fallback_feature in ("DISTANCE_TO_EDGE", "N_SPHERE_RADIUS"):
        voronoi = bases_mod.Voronoi(texture=darkroom.nodes.textures.Voronoi(voronoi_dimensions="4D", feature=fallback_feature, distance="MANHATTAN"))
        assert (voronoi.feature_cells.feature, voronoi.feature_cells.distance) == ("F1", "EUCLIDEAN")

    kept = bases_mod.Voronoi(texture=darkroom.nodes.textures.Voronoi(voronoi_dimensions="4D", feature="F2", distance="CHEBYCHEV"))
    assert kept.feature_cells == kept.texture

    pts = np.array([[0.1, 0.2, 0.3], [1.4, -0.7, 0.5], [-0.9, 1.8, -0.4], [2.3, 0.6, 1.1]], dtype=np.float32)
    p = darkroom.nodes.column("p", bpy.types.NodeSocketVector)
    expressions = tuple(expr for case in ordered for expr in bases_mod.drawn(case, p, 0.0, (0.0, 0.0, 0.0), NOTHING))
    results = settled(darkroom.nodes.sampled(darkroom.identity, {"p": pts}, *expressions))
    assert all(np.all(np.isfinite(values)) and float(np.ptp(values)) > 0.0 for values in results)


def test_emission_spectrum_evaluates_tint_unit_luminance_blackbody_and_gradient(darkroom: SimpleNamespace) -> None:
    """`spectrum` interpolates `Tint` linearly, yields unit-luminance CIE blackbodies for `Incandescence`, and evaluates host `ShaderNodeValToRGB` ramps for `Gradient`."""
    emission_mod = darkroom.module("effects.optics.emission")
    config = PyOpenColorIO.GetCurrentConfig()
    tones = np.array([0.0, 0.25, 0.5, 1.0], dtype=np.float64)

    tint = emission_mod.Tint(start=(0.2, 0.4, 0.8, 1.0), end=(1.0, 0.0, 0.2, 1.0))
    tinted = settled(emission_mod.spectrum(darkroom.identity, tint, tones, config))
    expected_tint = (1.0 - tones[:, None]) * np.array((0.2, 0.4, 0.8)) + tones[:, None] * np.array((1.0, 0.0, 0.2))
    np.testing.assert_allclose(tinted, expected_tint, atol=1e-6)

    incandescent = emission_mod.Incandescence(cool=2000.0, hot=10000.0)
    blackbodies = settled(emission_mod.spectrum(darkroom.identity, incandescent, tones, config))
    luma_weights = settled(darkroom.imaging.luma(config))
    np.testing.assert_allclose(blackbodies @ luma_weights, np.ones(len(tones)), atol=2e-3)
    assert float(blackbodies[0, 0] - blackbodies[0, 2]) > 0.0
    assert float(blackbodies[-1, 2] - blackbodies[-1, 0]) > 0.0

    ramp = darkroom.nodes.Ramp(stops=(darkroom.nodes.Stop(position=0.0, color=(0.1, 0.2, 0.3)), darkroom.nodes.Stop(position=1.0, color=(0.9, 0.8, 0.7))))
    graded = settled(emission_mod.spectrum(darkroom.identity, emission_mod.Gradient(ramp=ramp), tones, config))
    assert np.all(np.isfinite(graded))
    np.testing.assert_allclose(graded[0], (0.1, 0.2, 0.3), atol=2e-3)
    np.testing.assert_allclose(graded[-1], (0.9, 0.8, 0.7), atol=2e-3)


# --- [DETAIL]


def test_spatial_denoise_suppresses_isolated_firefly_and_sharpen_gates_halo_by_later_gain(darkroom: SimpleNamespace, scene: bpy.types.Scene, sampler: Sampler) -> None:
    """`SpatialDenoise` suppresses an isolated bright spike on a 5x5 Chebyshev ring and holds `cycles.use_denoising=False`; `Sharpen` boosts edges and attenuates under raised `LATER` gain."""
    detail_mod = darkroom.module("effects.optics.detail")
    exposure_mod = darkroom.module("effects.grade.exposure")

    scene.render.engine = "CYCLES"
    scene.cycles.use_denoising = True
    denoise_entry = darkroom.place(scene, detail_mod.spatial_denoise, values={"fireflies": True, "fireflies_threshold": 2.0, "frame_guides": "None"})
    assert scene.cycles.use_denoising is False

    spiked = np.full((16, 16, 4), (0.2, 0.2, 0.2, 1.0), dtype=np.float32)
    spiked[8, 8, :3] = 50.0
    cleaned = sampler((denoise_entry,), spiked)
    assert float(cleaned[8, 8, 0]) < 1.0
    assert_pixels_close(cleaned[2, 2, :3], np.array((0.2, 0.2, 0.2), dtype=np.float32), rtol=0.0, atol=5e-2, label="denoise-uniform-region")

    settled(darkroom.catalog.chain.removed(darkroom.identity, scene, denoise_entry.name))
    assert scene.cycles.use_denoising is True

    step = np.full((12, 12, 4), (0.1, 0.1, 0.1, 1.0), dtype=np.float32)
    step[:, 6:, :3] = 0.9
    sharp_unattenuated = darkroom.place(scene, detail_mod.sharpen, values={"sharpness": 1.0, exposure_mod.LATER.key: 1.0})
    sharp_gated = darkroom.place(scene, detail_mod.sharpen, values={"sharpness": 1.0, exposure_mod.LATER.key: 16.0})

    flat = np.full((12, 12, 4), (0.3, 0.3, 0.3, 1.0), dtype=np.float32)
    assert_pixels_close(sampler((sharp_unattenuated,), flat), flat, rtol=0.0, atol=1e-4, label="sharpen-flat-identity")

    out_open = sampler((sharp_unattenuated,), step)
    out_gated = sampler((sharp_gated,), step)
    overshoot_open = float(out_open[6, 6, 0] - step[6, 6, 0])
    overshoot_gated = float(out_gated[6, 6, 0] - step[6, 6, 0])
    assert overshoot_open > 0.05
    assert overshoot_gated < overshoot_open


# --- [LENS_AND_WARPS]


def test_lens_effects_cover_defocus_camera_iris_distortion_aberration_and_vignette(darkroom: SimpleNamespace, scene: bpy.types.Scene, sampler: Sampler) -> None:
    """`Defocus` copies camera iris and refuses `fstop <= 0`; `Distortion` is identity at 0; `Aberration` weights sum to 1 per channel; `Vignette` applies `cos^4` center-to-corner falloff."""
    lens_mod = darkroom.module("effects.optics.lens")

    camera = scene.camera
    assert camera is not None
    cam_data = camera.data
    assert isinstance(cam_data, bpy.types.Camera)
    cam_data.dof.use_dof = True
    cam_data.dof.aperture_fstop = 4.0
    cam_data.dof.aperture_blades = 7

    defocus_entry = darkroom.place(scene, lens_mod.defocus)
    assert cam_data.dof.use_dof is False

    match_iris = darkroom.op(lens_mod.defocus.registers[0].key)
    assert match_iris(name=defocus_entry.name) == {"FINISHED"}
    values = darkroom.render.valued(settled(darkroom.render.captured(darkroom.identity, defocus_entry)))
    assert values["depth_of_field_f_stop"] == pytest.approx(4.0, abs=1e-5)

    cam_data.dof.aperture_fstop = 0.0
    with pytest.raises(RuntimeError, match=r"f_stop|positive"):
        match_iris(name=defocus_entry.name)

    grad = np.zeros((16, 16, 4), dtype=np.float32)
    grad[..., 0] = np.linspace(0.1, 0.9, 16, dtype=np.float32)[None, :]
    grad[..., 1] = np.linspace(0.2, 0.8, 16, dtype=np.float32)[:, None]
    grad[..., 2] = 0.3
    grad[..., 3] = 1.0

    dist_zero = darkroom.place(scene, lens_mod.distortion, values={"distortion": 0.0})
    assert_pixels_close(sampler((dist_zero,), grad)[2:-2, 2:-2], grad[2:-2, 2:-2], rtol=0.0, atol=2e-3, label="distortion-zero-identity")

    spectrum = lens_mod.Aberration(samples=8).spectrum
    weight_sum = np.sum(np.asarray([weights for _, weights in spectrum], dtype=np.float64), axis=0)
    np.testing.assert_allclose(weight_sum, (1.0, 1.0, 1.0), atol=1e-6)
    uniform = np.full((12, 12, 4), (0.35, 0.25, 0.15, 1.0), dtype=np.float32)
    aberration_entry = darkroom.place(scene, lens_mod.aberration, values={"dispersion": 0.05, "axial": 0.0})
    assert_pixels_close(sampler((aberration_entry,), uniform), uniform, rtol=0.0, atol=2e-3, label="aberration-constant-field")

    vignette_entry = darkroom.place(scene, lens_mod.vignette, values={"falloff": "Natural"})
    vig_out = sampler((vignette_entry,), uniform, alpha=True, viewpoint=darkroom.render.CameraPose.FRONT)
    assert float(vig_out[6, 6, 0]) > float(vig_out[0, 0, 0])
    assert_pixels_close(vig_out[..., 3], uniform[..., 3], rtol=0.0, atol=1e-5, label="vignette-alpha")

    shaped_entry = darkroom.place(scene, lens_mod.vignette, values={"falloff": "Shaped", "shaped_feather": 0.4})
    shaped_out = sampler((shaped_entry,), uniform)
    assert float(shaped_out[6, 6, 0]) > float(shaped_out[0, 0, 0])


def test_transform_refuses_nonconvex_corner_pin_and_ortho_tilt_and_projection_modes_evaluate(darkroom: SimpleNamespace, scene: bpy.types.Scene, sampler: Sampler) -> None:
    """`Transform` refuses bowtie corner pins (`OUTSIDE`) and tilted perspective on `ORTHO` cameras; `Projection` evaluates all 4 modes to finite pixels."""
    warps_mod = darkroom.module("effects.optics.warps")
    transform_entry = darkroom.place(scene, warps_mod.transform)

    uniform = np.full((12, 12, 4), (0.2, 0.4, 0.6, 1.0), dtype=np.float32)
    assert_pixels_close(sampler((transform_entry,), uniform), uniform, rtol=0.0, atol=2e-3, label="transform-identity")

    settled(
        darkroom.render.entered(
            darkroom.identity,
            transform_entry,
            {
                "corner_pin": True,
                "corner_pin_top_left": (0.0, 1.0),
                "corner_pin_top_right": (1.0, 0.0),
                "corner_pin_bottom_right": (1.0, 1.0),
                "corner_pin_bottom_left": (0.0, 0.0),
            },
        )
    )
    refused(warps_mod.transform.checked(darkroom.identity, scene, Some(transform_entry)), darkroom.records.Reason.OUTSIDE)

    settled(darkroom.render.entered(darkroom.identity, transform_entry, {"corner_pin": False, "perspective_heading": 0.25}))
    camera = scene.camera
    assert camera is not None
    cam_data = camera.data
    assert isinstance(cam_data, bpy.types.Camera)
    cam_data.type = "ORTHO"
    refused(warps_mod.transform.checked(darkroom.identity, scene, Some(transform_entry)), darkroom.data.Refusal.REQUIRED)
    cam_data.type = "PERSP"
    settled(warps_mod.transform.checked(darkroom.identity, scene, Some(transform_entry)))

    grad = np.zeros((16, 16, 4), dtype=np.float32)
    grad[..., 0] = np.linspace(0.05, 0.95, 16, dtype=np.float32)[None, :]
    grad[..., 1] = np.linspace(0.1, 0.9, 16, dtype=np.float32)[:, None]
    grad[..., 2] = 0.25
    grad[..., 3] = 1.0
    outputs = {}
    for mode in ("Kaleidoscope", "Tiling", "Polar", "Panoramic"):
        proj_entry = darkroom.place(scene, warps_mod.projection, values={"mode": mode})
        out = sampler((proj_entry,), grad)
        assert np.all(np.isfinite(out))
        assert float(out[..., :3].min()) >= -1e-4
        assert float(out[..., :3].max()) <= 1.0 + 1e-4
        outputs[mode] = out
    assert not np.allclose(outputs["Kaleidoscope"], outputs["Polar"], atol=1e-2)
    assert not np.allclose(outputs["Tiling"], outputs["Panoramic"], atol=1e-2)


# --- [FLARES_MEDIA_AND_PARTICLES]


def test_flares_and_media_refuse_invalid_sources_and_cameras_and_emit_nonnegative_light(darkroom: SimpleNamespace, scene: bpy.types.Scene, sampler: Sampler) -> None:
    """`LensFlare`/`LightRays` refuse unbound `OBJECT` sources and `DIRECTION` on `ORTHO` cameras with `REQUIRED`; `Atmosphere` refuses `PANO`; `LensFlare` and `NoiseField` modulate radiance."""
    flares_mod = darkroom.module("effects.optics.flares")
    media_mod = darkroom.module("effects.optics.media")

    flare_entry = darkroom.place(scene, flares_mod.lens_flare)
    settled(darkroom.render.entered(darkroom.identity, flare_entry, {"source_kind": "Object"}))
    refused(flares_mod.lens_flare.checked(darkroom.identity, scene, Some(flare_entry)), darkroom.data.Refusal.REQUIRED)

    camera = scene.camera
    assert camera is not None
    cam_data = camera.data
    assert isinstance(cam_data, bpy.types.Camera)
    cam_data.type = "ORTHO"
    target = bpy.data.objects.new("SunDummy", None)
    scene.collection.objects.link(target)
    settled(darkroom.render.entered(darkroom.identity, flare_entry, {"source_object": target, "source_reading": "Direction"}))
    refused(flares_mod.lens_flare.checked(darkroom.identity, scene, Some(flare_entry)), darkroom.data.Refusal.REQUIRED)

    cam_data.type = "PANO"
    refused(media_mod.atmosphere.checked(darkroom.identity, scene, NOTHING), darkroom.data.Refusal.REQUIRED)
    cam_data.type = "PERSP"
    settled(media_mod.atmosphere.checked(darkroom.identity, scene, NOTHING))

    settled(darkroom.render.entered(darkroom.identity, flare_entry, {"source_kind": "Frame Position", "source_position": (0.5, 0.5)}))
    dark_plane = np.full((16, 16, 4), (0.05, 0.05, 0.05, 1.0), dtype=np.float32)
    flared = sampler((flare_entry,), dark_plane)
    assert np.all(np.isfinite(flared))
    assert float(flared[8, 8, 0]) > float(dark_plane[8, 8, 0])
    assert float(flared[..., :3].min()) >= float(dark_plane[..., :3].min()) - 1e-4

    field_entry = darkroom.place(scene, media_mod.noise_field)
    field_out = sampler((field_entry,), dark_plane)
    assert np.all(np.isfinite(field_out))
    assert not np.allclose(field_out[..., :3], dark_plane[..., :3], atol=1e-4)


def test_particles_cpu_prepared_early_out_and_emissive_energy_conservation(darkroom: SimpleNamespace) -> None:
    """`Particles.applied` short-circuits unchanged with zero standard error at `density == 0` or `obstruction == 1`, and deposits deterministic positive energy when emissive."""
    particles_mod = darkroom.module("effects.optics.particles")
    emission_mod = darkroom.module("effects.optics.emission")
    config = PyOpenColorIO.GetCurrentConfig()
    linear_rgb = lambda req, tones: emission_mod.spectrum(darkroom.identity, req, tones, config)

    base = np.full((16, 16, 4), (0.1, 0.1, 0.1, 1.0), dtype=np.float32)
    buf = settled(darkroom.imaging.located(base, OpenImageIO.ImageBuf(OpenImageIO.ImageSpec(16, 16, 4, OpenImageIO.FLOAT))))
    bounds = darkroom.imaging.Region()
    precision = darkroom.imaging.Precision(power=2, replicates=2)

    empty_cases = (
        particles_mod.Particles(population=darkroom.imaging.Population(density=0.0)),
        particles_mod.Particles(iris=darkroom.imaging.Aperture(obstruction=1.0)),
        particles_mod.Particles(coverage=None, emission=None),
    )
    for record in empty_cases:
        estimate = settled(record.applied(darkroom.identity, buf, bounds, frame=1.0, rate=24.0, shutter=(-0.25, 0.25), precision=precision, linear_rgb=linear_rgb))
        assert estimate.value is buf
        assert float(np.max(estimate.standard_error)) == 0.0

    lit = particles_mod.Particles(
        population=darkroom.imaging.Population(spacing=0.25, density=1.0, size=0.5, spread=0.0),
        coverage=None,
        emission=emission_mod.Emission(spectrum=emission_mod.Tint(start=(1.0, 0.5, 0.25, 1.0), end=(1.0, 0.5, 0.25, 1.0)), intensity=1.0),
        layers=1,
        depth=1.0,
        seed=7,
    )
    first = settled(lit.applied(darkroom.identity, buf, bounds, frame=1.0, rate=24.0, shutter=(0.0, 0.0), precision=precision, linear_rgb=linear_rgb))
    second = settled(lit.applied(darkroom.identity, buf, bounds, frame=1.0, rate=24.0, shutter=(0.0, 0.0), precision=precision, linear_rgb=linear_rgb))
    first_px = settled(darkroom.imaging.pixels(first.value))
    second_px = settled(darkroom.imaging.pixels(second.value))

    assert np.all(np.isfinite(first_px))
    assert np.array_equal(first_px, second_px)
    assert float(first_px[..., :3].sum()) > float(base[..., :3].sum())
    assert_pixels_close(first_px[..., 3], base[..., 3], rtol=0.0, atol=1e-6, label="emissive-particles-alpha")
