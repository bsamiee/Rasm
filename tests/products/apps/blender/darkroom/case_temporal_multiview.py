"""Compare sparse and dense temporal deliveries for native layers and views."""

from contextlib import closing
from importlib import import_module
from itertools import product
from pathlib import Path
from runpy import run_path
import subprocess
from types import ModuleType

import anyio
import bpy
from expression import Some
import numpy as np
import numpy.typing as npt
import OpenImageIO

# --- [OPERATIONS] -----------------------------------------------------------------------


def _pixels(path: Path) -> npt.NDArray[np.float32]:
    file: OpenImageIO.ImageInput | None = OpenImageIO.ImageInput.open(str(path))
    assert file is not None, path
    with closing(file):
        pixels = file.read_image(format=OpenImageIO.FLOAT)
    assert isinstance(pixels, np.ndarray), path
    assert np.isfinite(pixels).all(), path
    return np.asarray(pixels, dtype=np.float32)


# --- [COMPOSITION] ----------------------------------------------------------------------


def run(addon: ModuleType, artifacts: Path) -> None:
    """Render one moving scene with two active layers and two native stereo views."""
    sibling = Path(__file__).with_name("case_temporal.py")
    fixture = run_path(str(sibling))
    matched = run_path(str(sibling.with_name("case_temporal_dense.py")))["_matched"]
    ok = fixture["_ok"]
    renders = import_module(f"{addon.__name__}.render.renders")
    data = import_module(f"{addon.__name__}.rasm_extension.data")
    render = import_module(f"{addon.__name__}.rasm_extension.render")
    plans = import_module(f"{addon.__name__}.rasm_extension.render._sessions.plans")
    records = import_module(f"{addon.__name__}.rasm_records")
    rendering = import_module(f"{addon.__name__}.rasm_rendering")
    identity = ok(data.Identity.read(addon.__name__))
    scene, layer = bpy.context.scene, bpy.context.view_layer
    preferences, manager = bpy.context.preferences, bpy.context.window_manager
    assert scene is not None
    assert layer is not None
    assert preferences is not None
    assert manager is not None
    cycles = data.Snapshot.of(bpy.types.Scene, {("render", "engine"): "CYCLES", ("cycles", "device"): "CPU", ("cycles", "samples"): 1, ("cycles", "use_denoising"): False})
    ok(cycles.apply(scene).outcome)
    scene.render.resolution_x = scene.render.resolution_y = 64
    scene.render.resolution_percentage = 100
    scene.render.film_transparent = True
    scene.render.threads_mode, scene.render.threads = "FIXED", 2
    fixture["_SceneProof"](scene, artifacts).animate()
    camera, quad = scene.camera, bpy.context.object
    assert camera is not None
    optics = camera.data
    assert isinstance(optics, bpy.types.Camera)
    assert quad is not None
    scene.render.use_multiview = True
    scene.render.views_format = "STEREO_3D"
    scene.render.image_settings.views_format = "INDIVIDUAL"
    optics.stereo.convergence_mode = "PARALLEL"
    optics.stereo.interocular_distance = 4
    suffixes = tuple(view.file_suffix for view in scene.render.stereo_views if view.use)
    assert len(suffixes) == 2, suffixes
    assert len(set(suffixes)) == 2, suffixes
    extras = bpy.data.collections.new("Second layer only")
    scene.collection.children.link(extras)
    duplicate = quad.copy()
    assert duplicate is not None
    duplicate.delta_location.x = 12
    extras.objects.link(duplicate)
    layer.layer_collection.children[extras.name].exclude = True
    secondary = scene.view_layers.new("Second layer")
    layers = (layer.name, secondary.name)
    settings = ok(renders.temporal_denoise.settings.bound(identity)).struct(scene)
    settings.enabled, settings.value, settings.max_weight, settings.tolerance = True, 1, 0.25, 0.125

    queue = next(row for row in renders.rows if isinstance(row, render.QueueRun))
    host = rendering.HostCommands(
        binary=bpy.app.binary_path, folder=str(identity.folder / "runs"), commands={command: identity.identifier(command) for command in rendering.RunCommand}, logs=identity.reports.handler
    )
    receipt = ok(queue.record.attachment.bound(identity)).struct(manager)
    options = ok(queue.preference.read(identity))
    options.kind, options.folder = "JobFile", str(artifacts)
    options.awake, options.shutdown, options.topic = False, False, ""
    assert not options.shutdown
    domain, operator = identity.name(bpy.types.Operator, queue.dispatching.key).split(".", 1)
    dispatch = getattr(getattr(bpy.ops, domain), operator)
    source = artifacts / "Motion_001.blend"

    async def prepared(key: str) -> None:
        refused = records.RecordFile(path=host.path(key, rendering.RunFile.REFUSED), decoder=plans.REFUSED_DECODER)
        with anyio.fail_after(30):
            while not host.path(key, rendering.RunFile.SENT).is_file():
                fault = ok(refused.found())
                assert fault.is_none(), fault
                await anyio.sleep(0.01)

    sparse, dense = range(1, 6, 2), range(1, 6)
    for mode, frames in (("sparse", sparse), ("dense", dense)):
        output = artifacts / mode
        output.mkdir()
        preferences.filepaths.render_output_directory = str(output)
        assert bpy.ops.wm.save_userpref() == {"FINISHED"}
        scene.frame_start, scene.frame_end, scene.frame_step = frames.start, frames[-1], frames.step
        scene.frame_set(frames.start)
        assert bpy.ops.wm.save_as_mainfile(filepath=str(source)) == {"FINISHED"}
        assert dispatch(scope="SCENE") == {"FINISHED"}
        pending = receipt.dispatched
        assert isinstance(pending, Some), pending
        key = pending.value
        anyio.run(prepared, key)
        sent = ok(records.RecordFile(path=host.path(key, rendering.RunFile.SENT), decoder=plans.SENT_DECODER).read())
        job = rendering.Run(queue=sent.issued[0], target=rendering.LocalMachine(retries=0, sampled=False))
        command = host.argv(rendering.RunCommand.SUPERVISE, job)
        rendered = subprocess.run((command[0], "--offline-mode", *command[1:]), check=False, capture_output=True, timeout=90)
        assert rendered.returncode == 0, rendered.stdout.decode(errors="replace") + rendered.stderr.decode(errors="replace")
        progress = ok(records.RecordFile(path=host.path(job.key_for(sent.queue, host).hex(), rendering.RunFile.PROGRESS), decoder=rendering.PROGRESS_DECODER).read())
        assert progress.ending is rendering.Ending.SUCCEEDED, progress
        root = output / source.stem
        expected = {Path(f"v{version:03}", name, "beauty", f"{frame:04}{suffix}.exr") for version in (1, 2) for name in layers for suffix in suffixes for frame in frames}
        actual = {file.relative_to(root) for file in root.rglob("*.exr")}
        assert actual == expected, f"{root}\nmissing: {sorted(expected - actual)}\nunexpected: {sorted(actual - expected)}"

    changed = False
    footprints: set[bytes] = set()
    middle = sparse[len(sparse) // 2]
    for name, suffix, frame in product(layers, suffixes, sparse):
        file = Path(name, "beauty", f"{frame:04}{suffix}.exr")
        delivered = _pixels(artifacts / "sparse" / source.stem / "v002" / file)
        reference = _pixels(artifacts / "dense" / source.stem / "v002" / file)
        base = _pixels(artifacts / "sparse" / source.stem / "v001" / file)
        matched(artifacts, f"{name}-{suffix}-{frame}", delivered, reference, 1e-6)
        changed |= not np.allclose(delivered, base, rtol=0, atol=0.004)
        if frame == middle:
            footprints.add((delivered[..., 3] > 0.5).tobytes())
    assert changed, "Sparse temporal delivery matches every unblended frame"
    assert len(footprints) == len(layers) * len(suffixes), f"Found {len(footprints)} distinct foreground masks at frame {middle}"
