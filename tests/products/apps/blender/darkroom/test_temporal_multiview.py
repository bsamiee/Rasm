"""Sparse-vs-dense temporal parity across two active view layers and two native stereo views."""

from collections.abc import Callable
from itertools import product, starmap
from pathlib import Path
import subprocess

import bpy
import numpy
import pytest

from rasm.blender.render.sessions.planning import RenderScope, Sent
from rasm.blender_host.bench.devices import configure_cycles_cpu
from rasm.blender_host.pixels import assert_pixels_close, read_exr
from rasm.records.stores import RecordFile
from rasm.rendering.batch.host import HostCommands, RunCommand, RunFile
from rasm.rendering.batch.queue import Ending, PROGRESS_DECODER
from rasm.rendering.batch.supervision import LocalMachine, Run
from rasm.testing.outcomes import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.mark.blender_replay
@pytest.mark.timeout(180)
def test_sparse_and_dense_temporal_deliveries_match_across_layers_and_stereo_views(
    temporal_delivery: bpy.types.Scene,
    motion_scene: tuple[bpy.types.Object, tuple[tuple[int, int, float], ...]],
    blender_artifacts: Path,
    prepare_queue: Callable[[Path, RenderScope], tuple[HostCommands, Sent]],
) -> None:
    """Sparse and dense delivery pixels match across two layers and stereo views."""
    layer = bpy.context.view_layer
    assert layer is not None

    configure_cycles_cpu(temporal_delivery, threads=2)
    quad, _ = motion_scene
    camera = temporal_delivery.camera
    assert camera is not None
    optics = camera.data
    assert isinstance(optics, bpy.types.Camera)

    temporal_delivery.render.use_multiview = True
    temporal_delivery.render.views_format = "STEREO_3D"
    temporal_delivery.render.image_settings.views_format = "INDIVIDUAL"
    optics.stereo.convergence_mode = "PARALLEL"
    optics.stereo.interocular_distance = 4.0
    suffixes = tuple(view.file_suffix for view in temporal_delivery.render.stereo_views if view.use)
    assert len(suffixes) == 2, suffixes
    assert len(set(suffixes)) == 2, suffixes

    extras = bpy.data.collections.new("Second layer only")
    temporal_delivery.collection.children.link(extras)
    duplicate = quad.copy()
    assert duplicate is not None
    duplicate.delta_location.x = 12.0
    extras.objects.link(duplicate)
    layer.layer_collection.children[extras.name].exclude = True
    secondary = temporal_delivery.view_layers.new("Second layer")
    layers = (layer.name, secondary.name)

    sparse, dense = range(1, 6, 2), range(1, 6)

    def verify_render(mode: str, frames: range) -> Path:
        output = blender_artifacts / mode
        output.mkdir()
        source = output / "Motion_001.blend"
        temporal_delivery.frame_start, temporal_delivery.frame_end, temporal_delivery.frame_step = frames.start, frames[-1], frames.step
        temporal_delivery.frame_set(frames.start)
        assert bpy.ops.wm.save_as_mainfile(filepath=str(source)) == {"FINISHED"}
        host, sent = prepare_queue(output, RenderScope.SCENE)
        job = Run(queue=sent.issued[0], target=LocalMachine(retries=0, sampled=False))
        command = host.argv(RunCommand.SUPERVISE, job)
        log = blender_artifacts / f"{mode}.stdout"
        with log.open("wb") as output_stream:
            rendered = subprocess.run((command[0], "--offline-mode", *command[1:]), stdout=output_stream, stderr=subprocess.STDOUT, timeout=90)
        assert rendered.returncode == 0, log.read_text(encoding="utf-8", errors="replace")

        progress = settled(RecordFile(path=host.path(job.key_for(sent.queue, host).hex(), RunFile.PROGRESS), decoder=PROGRESS_DECODER).read())
        assert progress.ending is Ending.SUCCEEDED, progress

        root = output / source.stem
        expected = {Path(f"v{version:03}", name, "beauty", f"{frame:04}{suffix}.exr") for version in (1, 2) for name in layers for suffix in suffixes for frame in frames}
        actual = {file.relative_to(root) for file in root.rglob("*.exr")}
        assert actual == expected, f"{root}\nmissing: {sorted(expected - actual)}\nunexpected: {sorted(actual - expected)}"
        return root

    sparse_root, dense_root = starmap(verify_render, (("sparse", sparse), ("dense", dense)))
    middle = sparse[len(sparse) // 2]

    def checked(name: str, suffix: str, frame: int) -> tuple[bool, bytes | None]:
        rel = Path(name, "beauty", f"{frame:04}{suffix}.exr")
        delivered = read_exr(sparse_root / "v002" / rel)
        reference = read_exr(dense_root / "v002" / rel)
        base = read_exr(sparse_root / "v001" / rel)
        assert_pixels_close(delivered, reference, rtol=0.0, atol=1e-6, artifacts=blender_artifacts, label=f"{name}-{suffix}-{frame}")
        return not numpy.allclose(delivered, base, rtol=0.0, atol=0.004), (delivered[..., 3] > 0.5).tobytes() if frame == middle else None

    proofs = tuple(starmap(checked, product(layers, suffixes, sparse)))
    assert any(changed for changed, _ in proofs), "Sparse temporal delivery matches every unblended frame"
    footprints = {mask for _, mask in proofs if mask is not None}
    assert len(footprints) == len(layers) * len(suffixes), f"Found {len(footprints)} distinct foreground masks at frame {middle}"
