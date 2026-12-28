"""Darkroom optics and their rendered effects."""

import bpy
from expression import NOTHING, Some
from msgspec.structs import replace
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO
import pytest

from rasm.addons.addon import Addon
from rasm.blender_host.compositing import EffectPlacement, PreviewSampler
from rasm.blender_host.pixels import assert_pixels_close
from rasm.blender_host.plugin import Extension
from rasm.compositing.effects.inputs import entered
from rasm.compositing.effects.records import Entry
from rasm.compositing.effects.registration import SceneEffects
from rasm.compositing.operations.emission import Tint
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.writes import write
from rasm.rasters.frames import Raster, Rectangle
from rasm.rasters.sampling.integration import Population
from rasm.records.faults import Reason
from rasm.render.previews.studio import CameraPose
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_denoise_suppresses_isolated_firefly_and_sharpen_gates_halo_by_later_gain(
    extension: Extension, addon: Addon, offered: SceneEffects, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler
) -> None:
    """Denoise removes a lone bright pixel and holds Cycles' own denoiser off. Sharpen raises an edge, less so under a later exposure gain."""
    detail_mod = extension.module("rasm.compositing.effects.filters.detail")
    exposure_mod = extension.module("rasm.compositing.effects.color.exposure")

    settled(write(camera_scene, {"render.engine": "CYCLES", "cycles.use_denoising": True}))
    denoise_entry = place_effect(camera_scene, detail_mod.denoise, values={"fireflies": True, "fireflies_threshold": 2.0, "frame_guides": "None"})
    assert camera_scene.path_resolve("cycles.use_denoising") is False

    spiked = numpy.full((16, 16, 4), (0.2, 0.2, 0.2, 1.0), dtype=numpy.float32)
    spiked[8, 8, :3] = 50.0
    cleaned = sampler((denoise_entry,), spiked)
    assert float(cleaned[8, 8, 0]) < 1.0
    assert_pixels_close(cleaned[2, 2, :3], numpy.array((0.2, 0.2, 0.2), dtype=numpy.float32), rtol=0.0, atol=5e-2, label="denoise-uniform-region")

    settled(offered.removed(addon, camera_scene, denoise_entry.name))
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


def test_aperture_diffraction_spreads_highlights_beyond_the_source(extension: Extension, addon: Addon, offered: SceneEffects, camera_scene: bpy.types.Scene, sampler: PreviewSampler) -> None:
    """Aperture diffraction adds light around a bright source and leaves a picture below the threshold as it is."""
    effect = extension.module("rasm.compositing.effects.camera.glare").aperture_diffraction
    frames = extension.module(Raster.__module__)
    raster = frames.Raster(bounds=frames.Rectangle(), shape=(32, 32))
    camera_scene.render.resolution_y, camera_scene.render.resolution_x = raster.shape
    record = extension.vendored(Entry)(effect.record(pupil=replace(effect.record().pupil, core=0.1)))
    entry = settled(offered.placed(addon, camera_scene, effect, record, rasters=Some((raster, raster))))

    plate = numpy.full((*raster.shape, 4), (0.0, 0.0, 0.0, 1.0), dtype=numpy.float32)
    plate[15, 12, :3] = (0.4, 0.3, 0.2)
    assert_pixels_close(sampler((entry,), plate), plate, atol=1e-4, label="diffraction-below-threshold")
    plate[15, 12, :3] *= 32.0
    spread = sampler((entry,), plate)
    assert float(spread[13:18, 10:15, :3].sum() - spread[15, 12, :3].sum()) > 0.01


def test_uniform_defocus_keeps_light_at_a_fractional_radius_and_fringes_its_rim(extension: Extension, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler) -> None:
    """A point blurred evenly keeps its light at a radius between whole pixels, a wider blur dims its middle, and a fringe parts red from blue."""
    defocus = extension.module("rasm.compositing.effects.camera.lens").defocus
    camera_scene.render.resolution_y = camera_scene.render.resolution_x = 32
    point = numpy.full((32, 32, 4), (0.0, 0.0, 0.0, 1.0), dtype=numpy.float32)
    point[16, 16, :3] = 10.0

    def blurred(radius: float, fringe: float = 0.0) -> NDArray[numpy.float32]:
        entry = place_effect(camera_scene, defocus, values={"focus": "Uniform", "max_blur": radius / 32.0, "fringe": fringe, "iris_blades": 6})
        return sampler((entry,), point)

    narrow, wide = blurred(2.25), blurred(4.0)
    numpy.testing.assert_allclose(narrow[..., :3].sum(axis=(0, 1)), (10.0, 10.0, 10.0), rtol=1e-2)
    assert_pixels_close(narrow[..., 0], narrow[..., 2], rtol=0.0, atol=1e-4, label="defocus-without-fringe")
    assert float(wide[16, 16, 0]) < float(narrow[16, 16, 0]) < float(point[16, 16, 0])
    fringed = blurred(4.0, 0.35)
    assert not numpy.allclose(fringed[..., 0], fringed[..., 2], atol=1e-3)


def test_streaks_reach_the_same_share_of_a_small_and_a_large_picture(extension: Extension, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler) -> None:
    """A streak of a quarter of the frame lights the same share of the frame at two resolutions."""
    entry = place_effect(camera_scene, extension.module("rasm.compositing.effects.camera.glare").streaks, values={"length": 0.25, "color": (1.0, 1.0, 1.0, 1.0)})

    def reach(side: int) -> float:
        camera_scene.render.resolution_y = camera_scene.render.resolution_x = side
        plate = numpy.full((side, side, 4), (0.0, 0.0, 0.0, 1.0), dtype=numpy.float32)
        plate[side // 2, side // 2, :3] = 500.0
        (lit,) = numpy.nonzero(sampler((entry,), plate)[side // 2, :, 0] > 0.01)
        return float(lit.max() - lit.min()) / side

    assert reach(128) == pytest.approx(reach(64), abs=0.06)


def test_lens_effects_cover_camera_iris_distortion_aberration_and_vignette(
    extension: Extension, addon: Addon, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler
) -> None:
    """Defocus copies the camera's iris and refuses an f-stop of zero. Lens Distortion at zero and Chromatic Aberration of an even picture change nothing. Vignette darkens the corners and spares highlights."""
    inputs = extension.module(entered.__module__)
    lens_mod = extension.module("rasm.compositing.effects.camera.lens")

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
    assert settled(call_operator(addon.name(bpy.types.Operator, match_iris), {"name": defocus_entry.name})) == {"FINISHED"}
    values = inputs.valued(settled(inputs.captured(addon, defocus_entry)))
    assert values["depth_of_field_f_stop"] == pytest.approx(4.0, abs=1e-5)
    assert values["iris_blades"] == 7

    dof.aperture_fstop = 0.0
    closed = refused(call_operator(addon.name(bpy.types.Operator, match_iris), {"name": defocus_entry.name}), BlenderReason.REFUSED, cause=RuntimeError)
    assert any(word in str(closed[0].cause) for word in ("f_stop", "positive"))

    grad = numpy.full((16, 16, 4), (0.0, 0.0, 0.3, 1.0), dtype=numpy.float32)
    grad[..., 0] = numpy.linspace(0.1, 0.9, 16, dtype=numpy.float32)[None, :]
    grad[..., 1] = numpy.linspace(0.2, 0.8, 16, dtype=numpy.float32)[:, None]

    straight = place_effect(camera_scene, lens_mod.lens_distortion, values={"distortion": 0.0})
    assert_pixels_close(sampler((straight,), grad)[2:-2, 2:-2], grad[2:-2, 2:-2], rtol=0.0, atol=2e-3, label="distortion-zero-identity")

    uniform = numpy.full((12, 12, 4), (0.35, 0.25, 0.15, 1.0), dtype=numpy.float32)
    aberration_entry = place_effect(camera_scene, lens_mod.chromatic_aberration, values={"dispersion": 0.05, "axial": 0.0})
    assert_pixels_close(sampler((aberration_entry,), uniform), uniform, rtol=0.0, atol=2e-3, label="aberration-constant-field")

    vignette_entry = place_effect(camera_scene, lens_mod.vignette, values={"falloff": "Natural"})
    vig_out = sampler((vignette_entry,), uniform, alpha=True, viewpoint=extension.vendored(CameraPose).FRONT)
    assert float(vig_out[6, 6, 0]) > float(vig_out[0, 0, 0])
    assert_pixels_close(vig_out[..., 3], uniform[..., 3], rtol=0.0, atol=1e-5, label="vignette-alpha")

    oval = {"falloff": "Shaped", "shaped_outline": "Ellipse", "shaped_size": (0.4, 0.4), "shaped_feather": 0.3}
    shaped_out = sampler((place_effect(camera_scene, lens_mod.vignette, values=oval),), uniform)
    assert float(shaped_out[6, 6, 0]) > float(shaped_out[0, 0, 0])
    none = place_effect(camera_scene, lens_mod.vignette, values={**oval, "amount": 0.0})
    assert_pixels_close(sampler((none,), uniform), uniform, rtol=0.0, atol=1e-4, label="vignette-zero-amount-identity")

    bright = numpy.full((12, 12, 4), (2.0, 2.0, 2.0, 1.0), dtype=numpy.float32)
    open_corner, spared_corner = (
        float(sampler((place_effect(camera_scene, lens_mod.vignette, values={**oval, "amount": 0.8, "highlights": highlights}),), bright)[0, 0, 0]) for highlights in (0.0, 0.7)
    )
    assert spared_corner > open_corner


def test_transform_refuses_nonconvex_corner_pin_and_orthographic_tilt(
    extension: Extension, addon: Addon, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler
) -> None:
    """Transform refuses crossed corner pins and perspective tilt on an orthographic camera."""
    inputs = extension.module(entered.__module__)

    transform = extension.module("rasm.compositing.effects.warping.transform").transform
    transform_entry = place_effect(camera_scene, transform)

    uniform = numpy.full((12, 16, 4), (0.2, 0.4, 0.6, 1.0), dtype=numpy.float32)
    uniform[4:7, 9:11, :3] = (0.7, 0.1, 0.3)
    assert_pixels_close(sampler((transform_entry,), uniform), uniform, rtol=0.0, atol=2e-3, label="transform-identity")

    settled(
        inputs.entered(
            addon,
            transform_entry,
            {"corner_pin": True, "corner_pin_top_left": (0.0, 1.0), "corner_pin_top_right": (1.0, 0.0), "corner_pin_bottom_right": (1.0, 1.0), "corner_pin_bottom_left": (0.0, 0.0)},
        )
    )
    refused(transform.checked(addon, camera_scene, Some(transform_entry)), extension.vendored(Reason).OUTSIDE)

    settled(inputs.entered(addon, transform_entry, {"corner_pin": False, "perspective_heading": 0.25}))
    camera = camera_scene.camera
    assert camera is not None
    cam_data = camera.data
    assert isinstance(cam_data, bpy.types.Camera)
    cam_data.type = "ORTHO"
    refused(transform.checked(addon, camera_scene, Some(transform_entry)), extension.vendored(Reason).UNMET)
    cam_data.type = "PERSP"
    settled(transform.checked(addon, camera_scene, Some(transform_entry)))


def test_flares_and_fog_refuse_invalid_sources_and_cameras_and_emit_nonnegative_light(
    extension: Extension, addon: Addon, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler
) -> None:
    """A flare refuses an object source without an object, and a distant light through an orthographic camera. Fog refuses a panoramic camera and leaves what lies past its cutoff. Flare and fractal noise add light."""
    inputs = extension.module(entered.__module__)

    flares_mod = extension.module("rasm.compositing.effects.camera.flares")
    fog = extension.module("rasm.compositing.effects.fog").fog

    flare_entry = place_effect(camera_scene, flares_mod.lens_flare)
    settled(inputs.entered(addon, flare_entry, {"source_kind": "Object"}))
    refused(flares_mod.lens_flare.checked(addon, camera_scene, Some(flare_entry)), extension.vendored(Reason).ABSENT)

    camera = camera_scene.camera
    assert camera is not None
    cam_data = camera.data
    assert isinstance(cam_data, bpy.types.Camera)
    cam_data.type = "ORTHO"
    target = bpy.data.objects.new("SunDummy", None)
    camera_scene.collection.objects.link(target)
    settled(inputs.entered(addon, flare_entry, {"source_object": target, "source_kind": "Sun"}))
    refused(flares_mod.lens_flare.checked(addon, camera_scene, Some(flare_entry)), extension.vendored(Reason).UNMET)

    cam_data.type = "PANO"
    refused(fog.checked(addon, camera_scene, NOTHING), extension.vendored(Reason).UNMET)
    cam_data.type = "PERSP"
    settled(fog.checked(addon, camera_scene, NOTHING))

    settled(inputs.entered(addon, flare_entry, {"source_kind": "Frame Position", "source_position": (0.5, 0.5)}))
    dark_plane = numpy.full((16, 16, 4), (0.05, 0.05, 0.05, 1.0), dtype=numpy.float32)
    flared = sampler((flare_entry,), dark_plane)
    assert float(flared[8, 8, 0]) > float(dark_plane[8, 8, 0])
    assert float(flared[..., :3].min()) >= float(dark_plane[..., :3].min()) - 1e-4

    field_entry = place_effect(camera_scene, extension.module("rasm.compositing.effects.patterns.fractal_noise").fractal_noise)
    field_out = sampler((field_entry,), dark_plane)
    assert not numpy.allclose(field_out[..., :3], dark_plane[..., :3], atol=1e-4)

    beyond = place_effect(camera_scene, fog, values={"visibility": 1.0, "cutoff": True, "cutoff_distance": 0.0})
    assert_pixels_close(sampler((beyond,), dark_plane), dark_plane, rtol=0.0, atol=1e-4, label="fog-past-cutoff")


def test_particles_cpu_prepared_early_out_and_emissive_energy_conservation(extension: Extension, addon: Addon, ocio_config: PyOpenColorIO.Config) -> None:
    """`Particles.applied` short-circuits unchanged with zero standard error at `density == 0` or `obstruction == 1`, and deposits deterministic positive energy when emissive."""
    integration = extension.module(Population.__module__)

    particles_mod = extension.module("rasm.compositing.effects.particles")
    emission = extension.module(Tint.__module__)
    defaults = particles_mod.particles.record()
    tinted = defaults.cover.kind
    linear_rgb = lambda req, tones: emission.spectrum(addon, req, tones, ocio_config)

    base = numpy.full((16, 16, 4), (0.1, 0.1, 0.1, 1.0), dtype=numpy.float32)
    base[2:8, 4:11, 3] = 0.4
    buf = OpenImageIO.ImageBuf(base)
    bounds = extension.vendored(Rectangle)()
    precision = integration.Precision(power=2, replicates=2)

    empty_cases = (
        particles_mod.particles.record(population=integration.Population(density=0.0)),
        particles_mod.particles.record(iris=replace(particles_mod.particles.record().iris, obstruction=1.0)),
        particles_mod.particles.record(cover=replace(defaults.cover, use=False)),
    )
    assert all(
        estimate.value is buf and float(numpy.max(estimate.standard_error)) == 0.0
        for record in empty_cases
        for estimate in (settled(record.applied(addon, buf, bounds, frame=1.0, rate=24.0, shutter=(-0.25, 0.25), precision=precision, linear_rgb=linear_rgb)),)
    )

    lit = particles_mod.particles.record(
        population=integration.Population(spacing=0.25, density=1.0, size=0.5, spread=0.0),
        cover=replace(defaults.cover, use=False),
        emission=replace(defaults.emission, use=True, kind=tinted, tint=emission.Tint(start=(1.0, 0.5, 0.25, 1.0), end=(1.0, 0.5, 0.25, 1.0)), intensity=1.0),
        layers=1,
        depth=1.0,
        seed=7,
    )
    first = settled(lit.applied(addon, buf, bounds, frame=1.0, rate=24.0, shutter=(0.0, 0.0), precision=precision, linear_rgb=linear_rgb))
    second = settled(lit.applied(addon, buf, bounds, frame=1.0, rate=24.0, shutter=(0.0, 0.0), precision=precision, linear_rgb=linear_rgb))
    first_px, second_px = (numpy.asarray(result.value.get_pixels(OpenImageIO.FLOAT)) for result in (first, second))

    assert numpy.array_equal(first_px, second_px)
    added = first_px[..., :3] - base[..., :3]
    assert float(added[..., 0].sum()) > 0.0
    assert_pixels_close(added[..., 1], added[..., 0] * 0.5, atol=1e-6, label="emission-green")
    assert_pixels_close(added[..., 2], added[..., 0] * 0.25, atol=1e-6, label="emission-blue")
    assert_pixels_close(first_px[..., 3], base[..., 3], rtol=0.0, atol=1e-6, label="emissive-particles-alpha")
