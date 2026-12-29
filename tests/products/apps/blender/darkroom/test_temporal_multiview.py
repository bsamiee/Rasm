"""Sparse and dense temporal delivery across view layers and stereo views."""

from collections.abc import Callable, Iterator, Mapping
from datetime import timedelta
from itertools import product
from pathlib import Path

import bpy
import numpy
import pytest

from rasm.blender_host.pixels import assert_pixels_close, read_exr
from rasm.blender_host.plugin import Extension
from rasm.blender_host.scenes import use_cycles
from rasm.render.queues.plans import RenderScope
from rasm.render_jobs.queues.jobs import RenderQueue
from rasm.render_jobs.queues.progress import Status
from rasm.render_jobs.workers.supervision import HostCommands, Run, RunSettings, supervise
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.enable_socket
@pytest.mark.timeout(180)
def test_sparse_and_dense_temporal_deliveries_match_across_layers_and_stereo_views(
    extension: Extension,
    camera_scene: bpy.types.Scene,
    motion_scene: tuple[bpy.types.Object, Mapping[int, tuple[int, int, float]]],
    tmp_path: Path,
    prepare_queue: Callable[[Path, RenderScope, RunSettings], tuple[RenderQueue, Run, HostCommands]],
) -> None:
    """Sparse and dense delivery pixels match across two layers and stereo views."""
    layer = bpy.context.view_layer
    assert layer is not None
    succeeded = extension.vendored(Status).SUCCEEDED
    settings = extension.vendored(RunSettings)(retries=0, scout_frames=0, interval=timedelta(seconds=1))

    use_cycles(camera_scene, threads=2)
    quad, _ = motion_scene
    camera = camera_scene.camera
    assert camera is not None
    optics = camera.data
    assert isinstance(optics, bpy.types.Camera)

    camera_scene.render.use_multiview = True
    camera_scene.render.views_format = "STEREO_3D"
    camera_scene.render.image_settings.views_format = "INDIVIDUAL"
    optics.stereo.convergence_mode = "PARALLEL"
    optics.stereo.interocular_distance = 4.0
    suffixes = tuple(view.file_suffix for view in camera_scene.render.stereo_views if view.use)
    assert len(suffixes) == len(set(suffixes)) == 2, suffixes

    extras = bpy.data.collections.new("Second layer only")
    camera_scene.collection.children.link(extras)
    duplicate = quad.copy()
    assert duplicate is not None
    duplicate.delta_location.x = 12.0
    extras.objects.link(duplicate)
    layer.layer_collection.children[extras.name].exclude = True
    secondary = camera_scene.view_layers.new("Second layer")
    layers = (layer.name, secondary.name)

    dense = range(1, 6)
    sparse = dense[::2]

    def render(mode: str, frames: range) -> Path:
        output = tmp_path / mode
        output.mkdir()
        source = output / "Motion_001.blend"
        camera_scene.frame_start, camera_scene.frame_end, camera_scene.frame_step = (frames.start, frames[-1], frames.step)
        camera_scene.frame_set(frames.start)
        _, run, host = prepare_queue(source, RenderScope.SCENE, settings)
        progress = settled(extension.vendored(supervise)(run, host))
        assert progress.ending is succeeded, progress

        root = output / source.stem
        expected = {Path(f"v{version:03}", name, "beauty", f"{frame:04}{suffix}.exr") for version, name, suffix, frame in product((1, 2), layers, suffixes, frames)}
        actual = {file.relative_to(root) for file in root.rglob("*.exr")}
        assert actual == expected, f"{root}\nmissing: {sorted(expected - actual)}\nunexpected: {sorted(actual - expected)}"
        return root

    sparse_root = render("sparse", sparse)
    dense_root = render("dense", dense)
    middle = sparse[len(sparse) // 2]

    def masks() -> Iterator[bytes]:
        for name, suffix, frame in product(layers, suffixes, sparse):
            rel = Path(name, "beauty", f"{frame:04}{suffix}.exr")
            delivered = read_exr(sparse_root / "v002" / rel)
            reference = read_exr(dense_root / "v002" / rel)
            assert_pixels_close(delivered, reference, atol=1e-6, artifacts=tmp_path, label=f"{name}-{suffix}-{frame}")
            if frame == middle:
                base = read_exr(sparse_root / "v001" / rel)
                assert float(numpy.max(numpy.abs(delivered[..., :3] - base[..., :3]))) > 0.004, rel
                yield (delivered[..., 3] > 0.5).tobytes()

    footprints = set(masks())
    assert len(footprints) == len(layers) * len(suffixes), f"Found {len(footprints)} distinct foreground masks at frame {middle}"
