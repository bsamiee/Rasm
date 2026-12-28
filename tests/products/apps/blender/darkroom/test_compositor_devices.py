"""CPU and GPU compositor parity for Darkroom effects."""

from pathlib import Path

import bpy
import numpy
import pytest

from rasm.blender_host.compositing import EffectPlacement, PreviewSampler
from rasm.blender_host.pixels import assert_pixels_close
from rasm.blender_host.plugin import Extension
from rasm.testing.arrays import synthetic_hdr_grid

# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.usefixtures("gpu_backend")
@pytest.mark.parametrize("stops,formation", [pytest.param(0.75, False, id="exposure"), pytest.param(-0.5, True, id="display-formation")])
def test_gpu_compositor_matches_cpu_compositor(
    extension: Extension, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler, tmp_path: Path, stops: float, *, formation: bool
) -> None:
    """A placed stack sampled on the GPU compositor matches the same stack on the CPU compositor within float tolerance, both moving the plate."""
    exposure = extension.module("rasm.compositing.effects.color.exposure")
    first = place_effect(camera_scene, exposure.exposure, values={"stops": stops})
    effects = (extension.module("rasm.compositing.effects.color.tone").neutral, extension.module("rasm.compositing.effects.color.display").view_transform) if formation else ()
    entries = (first, *(place_effect(camera_scene, effect) for effect in effects))
    plate = synthetic_hdr_grid(48, 80, channels=3, seed=1187)
    camera_scene.render.compositor_device = "CPU"
    reference = sampler(entries, plate)
    camera_scene.render.compositor_device = "GPU"
    hardware = sampler(entries, plate)
    (preview,) = (scene for scene in bpy.data.scenes if scene.is_runtime_data)
    assert preview.render.compositor_device == "GPU"
    if not formation:
        assert_pixels_close(reference, plate * numpy.float32(2.0**stops), rtol=1e-4, atol=1e-5, label="cpu-exposure")
    else:
        assert not numpy.allclose(reference[..., :3], plate[..., :3], atol=1e-3)
    assert_pixels_close(hardware, reference, rtol=1e-3, atol=1e-4, artifacts=tmp_path, label="gpu-against-cpu")
