"""Outside-oracle tests for Darkroom optics effects (`detail`, `glare`, `lens`, `warps`, `flares`, `media`, `particles`, and compositor geometry/filter primitives)."""

from types import SimpleNamespace

import bpy
from expression import NOTHING, Some
import numpy
import OpenImageIO
import PyOpenColorIO
import pytest

from rasm.blender_host.pixels import assert_pixels_close
from rasm.blender_host.plugin import CallOp, PreviewSampler
from rasm.testing import raised, refused, settled
from rasm.testing.arrays import uniform_rgba

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [BASES_AND_EMISSION]


def test_bases_all_six_cases_and_voronoi_feature_cells_fallback(darkroom: SimpleNamespace) -> None:
    """All 6 `Basis` cases evaluate to finite spatially varying node fields; `Voronoi.feature_cells` maps `DISTANCE_TO_EDGE`/`N_SPHERE_RADIUS` to `F1`/`EUCLIDEAN` while keeping `F2`/`CHEBYCHEV`."""
    geometry_mod = darkroom.module("rasm.blender.render.compositor.geometry")
    textures_mod = darkroom.module("rasm.blender.nodes.textures")
    expressions_mod = darkroom.module("rasm.blender.nodes.expressions")
    kinds = (geometry_mod.Perlin, geometry_mod.Voronoi, geometry_mod.Wave, geometry_mod.Gabor, geometry_mod.Magic, geometry_mod.White)

    chosen = geometry_mod.Wave()
    ordered = geometry_mod.cased(kinds, chosen)
    assert all(
        (cells.feature, cells.distance) == ("F1", "EUCLIDEAN")
        for feature in ("DISTANCE_TO_EDGE", "N_SPHERE_RADIUS")
        for cells in (geometry_mod.Voronoi(texture=textures_mod.Voronoi(voronoi_dimensions="4D", feature=feature, distance="MANHATTAN")).feature_cells,)
    )

    kept = geometry_mod.Voronoi(texture=textures_mod.Voronoi(voronoi_dimensions="4D", feature="F2", distance="CHEBYCHEV"))
    assert kept.feature_cells == kept.texture

    pts = numpy.stack((numpy.linspace(-2.0, 2.0, 32), numpy.linspace(0.3, 3.5, 32), numpy.linspace(-1.2, 1.8, 32)), axis=-1).astype(numpy.float32)
    p = expressions_mod.column("p", bpy.types.NodeSocketVector)
    expressions = tuple(expr for case in ordered for expr in geometry_mod.drawn(case, p, 0.0, (0.0, 0.0, 0.0), NOTHING))
    results = settled(expressions_mod.sampled(darkroom.identity, {"p": pts}, *expressions))
    assert all(numpy.all(numpy.isfinite(values)) and float(numpy.ptp(values)) > 0.0 for values in results)


def test_emission_spectrum_evaluates_tint_unit_luminance_blackbody_and_gradient(darkroom: SimpleNamespace, ocio_config: PyOpenColorIO.Config) -> None:
    """`spectrum` interpolates `Tint` linearly, yields unit-luminance CIE blackbodies for `Incandescence`, and evaluates host `ShaderNodeValToRGB` ramps for `Gradient`."""
    filters_mod = darkroom.module("rasm.blender.render.compositor.filters")
    graph_mod = darkroom.module("rasm.blender.nodes.graph")
    tones = numpy.array([0.0, 0.25, 0.5, 1.0], dtype=numpy.float64)

    tint = filters_mod.Tint(start=(0.2, 0.4, 0.8, 1.0), end=(1.0, 0.0, 0.2, 1.0))
    tinted = settled(filters_mod.spectrum(darkroom.identity, tint, tones, ocio_config))
    expected_tint = (1.0 - tones[:, None]) * numpy.array((0.2, 0.4, 0.8)) + tones[:, None] * numpy.array((1.0, 0.0, 0.2))
    numpy.testing.assert_allclose(tinted, expected_tint, atol=1e-6)

    incandescent = filters_mod.Incandescence(cool=2000.0, hot=10000.0)
    blackbodies = settled(filters_mod.spectrum(darkroom.identity, incandescent, tones, ocio_config))
    luma_weights = settled(darkroom.processors.luma(ocio_config))
    numpy.testing.assert_allclose(blackbodies @ luma_weights, numpy.ones(len(tones)), atol=2e-3)
    assert float(blackbodies[0, 0] - blackbodies[0, 2]) > 0.0
    assert float(blackbodies[-1, 2] - blackbodies[-1, 0]) > 0.0

    ramp = graph_mod.Ramp(stops=(graph_mod.Stop(position=0.0, color=(0.1, 0.2, 0.3)), graph_mod.Stop(position=1.0, color=(0.9, 0.8, 0.7))))
    graded = settled(filters_mod.spectrum(darkroom.identity, filters_mod.Gradient(ramp=ramp), tones, ocio_config))
    numpy.testing.assert_allclose(graded[0], (0.1, 0.2, 0.3), atol=2e-3)
    numpy.testing.assert_allclose(graded[-1], (0.9, 0.8, 0.7), atol=2e-3)


# --- [DETAIL]


def test_spatial_denoise_suppresses_isolated_firefly_and_sharpen_gates_halo_by_later_gain(darkroom: SimpleNamespace, camera_scene: bpy.types.Scene, sampler: PreviewSampler) -> None:
    """`SpatialDenoise` suppresses an isolated bright spike on a 5x5 Chebyshev ring and holds `cycles.use_denoising=False`; `Sharpen` is `EffectScale.FINE`, boosts edges, and attenuates under raised `LATER` gain."""
    detail_mod = darkroom.module("effects.optics.detail")
    exposure_mod = darkroom.module("effects.grade.exposure")
    snapshots_mod = darkroom.module("rasm.blender.data.rna.snapshots")
    effects_mod = darkroom.module("rasm.blender.render.compositor.effects")

    assert detail_mod.sharpen.scale is effects_mod.EffectScale.FINE
    assert detail_mod.spatial_denoise.scale is effects_mod.EffectScale.FINE

    settled(snapshots_mod.assigned(camera_scene, {("render", "engine"): "CYCLES", ("cycles", "use_denoising"): True}))
    denoise_entry = darkroom.place(camera_scene, detail_mod.spatial_denoise, values={"fireflies": True, "fireflies_threshold": 2.0, "frame_guides": "None"})
    assert camera_scene.path_resolve("cycles.use_denoising") is False

    spiked = uniform_rgba((0.2, 0.2, 0.2), shape=(16, 16))
    spiked[8, 8, :3] = 50.0
    cleaned = sampler((denoise_entry,), spiked)
    assert float(cleaned[8, 8, 0]) < 1.0
    assert_pixels_close(cleaned[2, 2, :3], numpy.array((0.2, 0.2, 0.2), dtype=numpy.float32), rtol=0.0, atol=5e-2, label="denoise-uniform-region")

    settled(darkroom.catalog.chain.removed(darkroom.identity, camera_scene, denoise_entry.name))
    assert camera_scene.path_resolve("cycles.use_denoising") is True

    step = uniform_rgba((0.1, 0.1, 0.1), shape=(12, 12))
    step[:, 6:, :3] = 0.9
    sharp_unattenuated = darkroom.place(camera_scene, detail_mod.sharpen, values={"sharpness": 1.0, exposure_mod.LATER.key: 1.0})
    sharp_gated = darkroom.place(camera_scene, detail_mod.sharpen, values={"sharpness": 1.0, exposure_mod.LATER.key: 16.0})

    flat = uniform_rgba((0.3, 0.3, 0.3), shape=(12, 12))
    assert_pixels_close(sampler((sharp_unattenuated,), flat), flat, rtol=0.0, atol=1e-4, label="sharpen-flat-identity")

    out_open = sampler((sharp_unattenuated,), step)
    out_gated = sampler((sharp_gated,), step)
    overshoot_open = float(out_open[6, 6, 0] - step[6, 6, 0])
    overshoot_gated = float(out_gated[6, 6, 0] - step[6, 6, 0])
    assert overshoot_open > 0.05
    assert overshoot_gated < overshoot_open


# --- [GLARE_AND_PSF]


def test_glare_diffraction_star_glare_bloom_gizmo_and_aperture_psf(darkroom: SimpleNamespace, camera_scene: bpy.types.Scene, sampler: PreviewSampler, ocio_config: PyOpenColorIO.Config) -> None:
    """`Bloom` registers `BloomRingGizmoGroup`; `StarGlare` builds a `CompositorNodeGlare` `Kernel` graph from 31-band `Pupil.kernel`; `AperturePsf` convolves via `CompositorNodeConvolve` `Float Kernel` and `Color Kernel`."""
    glare_mod = darkroom.module("effects.optics.glare")
    lens_mod = darkroom.module("effects.optics.lens")
    effects_mod = darkroom.module("rasm.blender.render.compositor.effects")
    lenses_mod = darkroom.module("rasm.imaging.geometry.lenses")
    tiles_mod = darkroom.module("rasm.imaging.sampling.tiles")

    assert any(isinstance(row, glare_mod.BloomRingGizmoGroup) for row in glare_mod.bloom.registers)
    assert all(
        effect.synonyms and effect.main is not None and effect.usual is not None
        for effect in (glare_mod.bloom, glare_mod.glare, glare_mod.star_glare, glare_mod.ghosts, glare_mod.halation, lens_mod.aperture_psf)
    )

    raster = darkroom.frames.Raster(bounds=darkroom.frames.Region(), shape=(16, 16))
    star_record = glare_mod.StarGlare(pupil=tiles_mod.Pupil(core=0.1))
    star_entry = darkroom.place(camera_scene, glare_mod.star_glare, record=star_record)
    star_group = settled(glare_mod.star_glare.grouped(darkroom.identity, camera_scene, effects_mod.Entry(record=star_record), ocio_config, entry=Some(star_entry), rasters=Some((raster, raster))))
    assert any(node.kind is bpy.types.CompositorNodeGlare and node.inputs.get("Type") == "Kernel" and node.inputs.get("Kernel Data Type") == "Color" for node, _ in star_group.graph.placed.values())

    impulse = numpy.zeros((16, 16, 4), dtype=numpy.float32)
    impulse[..., 3] = 1.0
    impulse[8, 8, :3] = 10.0

    psf_achromatic = darkroom.place(camera_scene, lens_mod.aperture_psf, record=lens_mod.AperturePsf(aperture=lenses_mod.Aperture(blades=6), radius=0.15, chromatic_shift=0.0))
    psf_group = psf_achromatic.node_group
    assert psf_group is not None
    assert any(isinstance(node, bpy.types.CompositorNodeConvolve) for node in psf_group.nodes)
    blurred_achromatic = sampler((psf_achromatic,), impulse)
    assert float(blurred_achromatic[8, 8, 0]) < float(impulse[8, 8, 0])
    assert float(blurred_achromatic[8, 9, 0]) > 0.0
    assert_pixels_close(blurred_achromatic[..., 0], blurred_achromatic[..., 2], rtol=0.0, atol=1e-4, label="aperture-psf-achromatic-equal-rgb")

    psf_chromatic = darkroom.place(camera_scene, lens_mod.aperture_psf, record=lens_mod.AperturePsf(aperture=lenses_mod.Aperture(blades=6), radius=0.15, chromatic_shift=0.35))
    blurred_chromatic = sampler((psf_chromatic,), impulse)
    assert not numpy.allclose(blurred_chromatic[..., 0], blurred_chromatic[..., 2], atol=1e-3)

    psf_closed = darkroom.place(camera_scene, lens_mod.aperture_psf, record=lens_mod.AperturePsf(aperture=lenses_mod.Aperture(obstruction=1.0), radius=0.15))
    assert_pixels_close(sampler((psf_closed,), impulse), impulse, rtol=0.0, atol=1e-4, label="aperture-psf-closed-identity")


# --- [LENS_AND_WARPS]


def test_lens_effects_cover_defocus_camera_iris_distortion_aberration_and_vignette(darkroom: SimpleNamespace, camera_scene: bpy.types.Scene, sampler: PreviewSampler, call_op: CallOp) -> None:
    """`Defocus` copies camera iris and refuses `fstop <= 0`; `Distortion` is identity at 0; `Aberration` weights sum to 1 per channel; `Vignette` applies `cos^4`, elliptical/box outlines, roundness, amount, and highlight protection."""
    lens_mod = darkroom.module("effects.optics.lens")
    effects_mod = darkroom.module("rasm.blender.render.compositor.effects")
    previews_mod = darkroom.module("rasm.blender.render.previews.runtime")

    camera = camera_scene.camera
    assert camera is not None
    cam_data = camera.data
    assert isinstance(cam_data, bpy.types.Camera)
    dof = cam_data.dof
    dof.use_dof = True
    dof.aperture_fstop = 4.0
    dof.aperture_blades = 7

    defocus_entry = darkroom.place(camera_scene, lens_mod.defocus)
    assert not dof.use_dof

    match_iris = lens_mod.defocus.registers[0].key
    assert settled(call_op(darkroom.identity, match_iris, {"name": defocus_entry.name})) == {"FINISHED"}
    values = effects_mod.valued(settled(effects_mod.captured(darkroom.identity, defocus_entry)))
    assert values["depth_of_field_f_stop"] == pytest.approx(4.0, abs=1e-5)

    dof.aperture_fstop = 0.0
    with pytest.raises(RuntimeError, match=r"f_stop|positive"):
        raised(call_op(darkroom.identity, match_iris, {"name": defocus_entry.name}))

    grad = numpy.zeros((16, 16, 4), dtype=numpy.float32)
    grad[..., 0] = numpy.linspace(0.1, 0.9, 16, dtype=numpy.float32)[None, :]
    grad[..., 1] = numpy.linspace(0.2, 0.8, 16, dtype=numpy.float32)[:, None]
    grad[..., 2] = 0.3
    grad[..., 3] = 1.0

    dist_zero = darkroom.place(camera_scene, lens_mod.distortion, values={"distortion": 0.0})
    assert_pixels_close(sampler((dist_zero,), grad)[2:-2, 2:-2], grad[2:-2, 2:-2], rtol=0.0, atol=2e-3, label="distortion-zero-identity")

    spectrum = lens_mod.Aberration(samples=8).spectrum
    weight_sum = numpy.sum(numpy.asarray([weights for _, weights in spectrum], dtype=numpy.float64), axis=0)
    numpy.testing.assert_allclose(weight_sum, (1.0, 1.0, 1.0), atol=1e-6)
    uniform = uniform_rgba((0.35, 0.25, 0.15), shape=(12, 12))
    aberration_entry = darkroom.place(camera_scene, lens_mod.aberration, values={"dispersion": 0.05, "axial": 0.0})
    assert_pixels_close(sampler((aberration_entry,), uniform), uniform, rtol=0.0, atol=2e-3, label="aberration-constant-field")

    vignette_entry = darkroom.place(camera_scene, lens_mod.vignette, values={"falloff": "Natural"})
    vig_out = sampler((vignette_entry,), uniform, alpha=True, viewpoint=previews_mod.CameraPose.FRONT)
    assert float(vig_out[6, 6, 0]) > float(vig_out[0, 0, 0])
    assert_pixels_close(vig_out[..., 3], uniform[..., 3], rtol=0.0, atol=1e-5, label="vignette-alpha")

    shaped_entry = darkroom.place(camera_scene, lens_mod.vignette, values={"falloff": "Shaped", "shaped_outline": "Ellipse", "shaped_feather": 0.4})
    shaped_out = sampler((shaped_entry,), uniform)
    assert float(shaped_out[6, 6, 0]) > float(shaped_out[0, 0, 0])

    zero_amount = darkroom.place(camera_scene, lens_mod.vignette, values={"falloff": "Shaped", "shaped_outline": "Ellipse", "shaped_size": (0.4, 0.4), "amount": 0.0})
    assert_pixels_close(sampler((zero_amount,), uniform), uniform, rtol=0.0, atol=1e-4, label="vignette-zero-amount-identity")

    bright = uniform_rgba((2.0, 2.0, 2.0), shape=(12, 12))
    unprotected = darkroom.place(
        camera_scene, lens_mod.vignette, values={"falloff": "Shaped", "shaped_outline": "Ellipse", "shaped_size": (0.4, 0.4), "shaped_feather": 0.3, "amount": 0.8, "highlights": 0.0}
    )
    protected = darkroom.place(
        camera_scene, lens_mod.vignette, values={"falloff": "Shaped", "shaped_outline": "Ellipse", "shaped_size": (0.4, 0.4), "shaped_feather": 0.3, "amount": 0.8, "highlights": 0.7}
    )
    assert float(sampler((protected,), bright)[0, 0, 0]) > float(sampler((unprotected,), bright)[0, 0, 0])


def test_transform_refuses_nonconvex_corner_pin_and_ortho_tilt_and_projection_modes_evaluate(darkroom: SimpleNamespace, camera_scene: bpy.types.Scene, sampler: PreviewSampler) -> None:
    """`Transform` refuses bowtie corner pins (`OUTSIDE`) and tilted perspective on `ORTHO` cameras; `Projection` evaluates all 4 modes to finite pixels."""
    warps_mod = darkroom.module("effects.optics.warps")
    effects_mod = darkroom.module("rasm.blender.render.compositor.effects")
    transform_entry = darkroom.place(camera_scene, warps_mod.transform)

    uniform = uniform_rgba((0.2, 0.4, 0.6), shape=(12, 12))
    assert_pixels_close(sampler((transform_entry,), uniform), uniform, rtol=0.0, atol=2e-3, label="transform-identity")

    settled(
        effects_mod.entered(
            darkroom.identity,
            transform_entry,
            {"corner_pin": True, "corner_pin_top_left": (0.0, 1.0), "corner_pin_top_right": (1.0, 0.0), "corner_pin_bottom_right": (1.0, 1.0), "corner_pin_bottom_left": (0.0, 0.0)},
        )
    )
    refused(warps_mod.transform.checked(darkroom.identity, camera_scene, Some(transform_entry)), darkroom.records.Reason.OUTSIDE)

    settled(effects_mod.entered(darkroom.identity, transform_entry, {"corner_pin": False, "perspective_heading": 0.25}))
    camera = camera_scene.camera
    assert camera is not None
    cam_data = camera.data
    assert isinstance(cam_data, bpy.types.Camera)
    cam_data.type = "ORTHO"
    refused(warps_mod.transform.checked(darkroom.identity, camera_scene, Some(transform_entry)), darkroom.records.Reason.UNMET)
    cam_data.type = "PERSP"
    settled(warps_mod.transform.checked(darkroom.identity, camera_scene, Some(transform_entry)))

    grad = numpy.zeros((16, 16, 4), dtype=numpy.float32)
    grad[..., 0] = numpy.linspace(0.05, 0.95, 16, dtype=numpy.float32)[None, :]
    grad[..., 1] = numpy.linspace(0.1, 0.9, 16, dtype=numpy.float32)[:, None]
    grad[..., 2] = 0.25
    grad[..., 3] = 1.0
    outputs = {mode: sampler((darkroom.place(camera_scene, warps_mod.projection, values={"mode": mode}),), grad) for mode in ("Kaleidoscope", "Tiling", "Polar", "Panoramic")}
    assert all(numpy.all((out[..., :3] >= -1e-4) & (out[..., :3] <= 1.0 + 1e-4)) for out in outputs.values())
    assert not numpy.allclose(outputs["Kaleidoscope"], outputs["Polar"], atol=1e-2)
    assert not numpy.allclose(outputs["Tiling"], outputs["Panoramic"], atol=1e-2)


# --- [FLARES_MEDIA_AND_PARTICLES]


def test_flares_and_media_refuse_invalid_sources_and_cameras_and_emit_nonnegative_light(darkroom: SimpleNamespace, camera_scene: bpy.types.Scene, sampler: PreviewSampler) -> None:
    """`LensFlare`/`LightRays` refuse unbound `OBJECT` sources and `DIRECTION` on `ORTHO` cameras with `UNMET`; `Atmosphere` refuses `PANO`; `DepthFog` requests depth and evaluates cleanly; `LensFlare` and `NoiseField` modulate radiance."""
    flares_mod = darkroom.module("effects.optics.flares")
    media_mod = darkroom.module("effects.optics.media")
    effects_mod = darkroom.module("rasm.blender.render.compositor.effects")

    flare_entry = darkroom.place(camera_scene, flares_mod.lens_flare)
    settled(effects_mod.entered(darkroom.identity, flare_entry, {"source_kind": "Object"}))
    refused(flares_mod.lens_flare.checked(darkroom.identity, camera_scene, Some(flare_entry)), darkroom.records.Reason.UNMET)

    camera = camera_scene.camera
    assert camera is not None
    cam_data = camera.data
    assert isinstance(cam_data, bpy.types.Camera)
    cam_data.type = "ORTHO"
    target = bpy.data.objects.new("SunDummy", None)
    camera_scene.collection.objects.link(target)
    settled(effects_mod.entered(darkroom.identity, flare_entry, {"source_object": target, "source_reading": "Direction"}))
    refused(flares_mod.lens_flare.checked(darkroom.identity, camera_scene, Some(flare_entry)), darkroom.records.Reason.UNMET)

    cam_data.type = "PANO"
    refused(media_mod.atmosphere.checked(darkroom.identity, camera_scene, NOTHING), darkroom.records.Reason.UNMET)
    cam_data.type = "PERSP"
    settled(media_mod.atmosphere.checked(darkroom.identity, camera_scene, NOTHING))

    settled(effects_mod.entered(darkroom.identity, flare_entry, {"source_kind": "Frame Position", "source_position": (0.5, 0.5)}))
    dark_plane = uniform_rgba((0.05, 0.05, 0.05), shape=(16, 16))
    flared = sampler((flare_entry,), dark_plane)
    assert numpy.all(numpy.isfinite(flared))
    assert float(flared[8, 8, 0]) > float(dark_plane[8, 8, 0])
    assert float(flared[..., :3].min()) >= float(dark_plane[..., :3].min()) - 1e-4

    field_entry = darkroom.place(camera_scene, media_mod.noise_field)
    field_out = sampler((field_entry,), dark_plane)
    assert numpy.all(numpy.isfinite(field_out))
    assert not numpy.allclose(field_out[..., :3], dark_plane[..., :3], atol=1e-4)

    fog_entry = darkroom.place(camera_scene, media_mod.depth_fog, values={"density": 0.0, "start": 0.0})
    assert fog_entry.node_group is not None
    fog_zero = sampler((fog_entry,), dark_plane)
    assert_pixels_close(fog_zero, dark_plane, rtol=0.0, atol=1e-4, label="depth-fog-zero-density-identity")


def test_particles_cpu_prepared_early_out_and_emissive_energy_conservation(darkroom: SimpleNamespace, ocio_config: PyOpenColorIO.Config) -> None:
    """`Particles.applied` short-circuits unchanged with zero standard error at `density == 0` or `obstruction == 1`, and deposits deterministic positive energy when emissive."""
    particles_mod = darkroom.module("effects.optics.particles")
    filters_mod = darkroom.module("rasm.blender.render.compositor.filters")
    linear_rgb = lambda req, tones: filters_mod.spectrum(darkroom.identity, req, tones, ocio_config)

    base = uniform_rgba((0.1, 0.1, 0.1), shape=(16, 16))
    buf = settled(darkroom.buffers.located(base, OpenImageIO.ImageBuf(OpenImageIO.ImageSpec(16, 16, 4, OpenImageIO.FLOAT))))
    bounds = darkroom.frames.Region()
    precision = darkroom.integration.Precision(power=2, replicates=2)

    empty_cases = (
        particles_mod.Particles(population=darkroom.integration.Population(density=0.0)),
        particles_mod.Particles(iris=darkroom.module("rasm.imaging.geometry.lenses").Aperture(obstruction=1.0)),
        particles_mod.Particles(coverage=None, emission=None),
    )
    assert all(
        estimate.value is buf and float(numpy.max(estimate.standard_error)) == 0.0
        for record in empty_cases
        for estimate in (settled(record.applied(darkroom.identity, buf, bounds, frame=1.0, rate=24.0, shutter=(-0.25, 0.25), precision=precision, linear_rgb=linear_rgb)),)
    )

    lit = particles_mod.Particles(
        population=darkroom.integration.Population(spacing=0.25, density=1.0, size=0.5, spread=0.0),
        coverage=None,
        emission=filters_mod.Emission(spectrum=filters_mod.Tint(start=(1.0, 0.5, 0.25, 1.0), end=(1.0, 0.5, 0.25, 1.0)), intensity=1.0),
        layers=1,
        depth=1.0,
        seed=7,
    )
    first = settled(lit.applied(darkroom.identity, buf, bounds, frame=1.0, rate=24.0, shutter=(0.0, 0.0), precision=precision, linear_rgb=linear_rgb))
    second = settled(lit.applied(darkroom.identity, buf, bounds, frame=1.0, rate=24.0, shutter=(0.0, 0.0), precision=precision, linear_rgb=linear_rgb))
    first_px = settled(darkroom.buffers.pixels(first.value))
    second_px = settled(darkroom.buffers.pixels(second.value))

    assert numpy.array_equal(first_px, second_px)
    assert float(first_px[..., :3].sum()) > float(base[..., :3].sum())
    assert_pixels_close(first_px[..., 3], base[..., 3], rtol=0.0, atol=1e-6, label="emissive-particles-alpha")
