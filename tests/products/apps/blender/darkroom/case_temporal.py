"""Sparse temporal deliveries from a resumed installed Blender queue."""

from collections.abc import Mapping
from contextlib import closing
from dataclasses import dataclass
from importlib import import_module
from pathlib import Path
import subprocess
import time
from types import ModuleType

import anyio
import bpy
from expression import Ok, Result, Some
import msgspec
import numpy as np
import OpenImageIO

# --- [CONSTANTS] ------------------------------------------------------------------------

_MOTION = ((30, 30, 0.25), (29, 31, 0.30), (32, 30, 0.50), (34, 34, 0.65), (31, 34, 0.35), (31, 31, 0.44), (34, 29, 0.20), (32, 32, 0.30), (30, 33, 0.60), (33, 32, 0.75))
_DELIVERY = (1, 3, 5, 7, 9)

# --- [MODELS] ---------------------------------------------------------------------------


class _CaptureRecord(msgspec.Struct, frozen=True):
    """Queue render log entry with the capture frame when present."""

    body: str
    attributes: Mapping[str, object]


@dataclass(frozen=True, slots=True)
class _SceneProof:
    """Authored host scene and the native output used to check both deliveries."""

    # --- [SCENE]

    scene: bpy.types.Scene
    artifacts: Path

    def animate(self) -> None:
        """Create a moving emissive quad with a known scene-linear value at each frame."""
        scene = self.scene
        bpy.data.objects.remove(bpy.data.objects["Cube"], do_unlink=True)
        camera = scene.camera
        assert camera is not None
        optics = camera.data
        assert isinstance(optics, bpy.types.Camera)
        camera.location = (0, 0, 16)
        camera.rotation_euler = (0, 0, 0)
        optics.type = "ORTHO"
        optics.ortho_scale = 64
        for frame in (2, 4):
            scene.timeline_markers.new(f"First shot {frame}", frame=frame).camera = camera
        for frame in (8, 9):
            cut = camera.copy()
            assert cut is not None
            scene.collection.objects.link(cut)
            scene.timeline_markers.new(f"Shot {frame}", frame=frame).camera = cut

        bpy.ops.mesh.primitive_plane_add(size=5)
        quad = bpy.context.object
        assert quad is not None
        mesh = quad.data
        assert isinstance(mesh, bpy.types.Mesh)
        material = bpy.data.materials.new("Temporal test emission")
        material.use_nodes = True
        tree = material.node_tree
        assert tree is not None
        tree.nodes.clear()
        output = tree.nodes.new("ShaderNodeOutputMaterial")
        emission = tree.nodes.new("ShaderNodeEmission")
        tree.links.new(emission.outputs[0], output.inputs["Surface"])
        color = emission.inputs["Color"]
        assert isinstance(color, bpy.types.NodeSocketColor)
        mesh.materials.append(material)
        for frame, (x, y, value) in enumerate(_MOTION, 1):
            quad.location = (x - 31.5, y - 31.5, 0)
            quad.keyframe_insert(data_path="location", frame=frame)
            color.default_value = (value, value, value, 1)
            color.keyframe_insert(data_path="default_value", frame=frame)

    def composite(self, data: ModuleType) -> None:
        """Apply one stop and write the composited result through a native file output."""
        tree = bpy.data.node_groups.new("One stop", "CompositorNodeTree")
        assert tree is not None
        interface = tree.interface
        assert interface is not None
        for socket in (interface.new_socket(name="Image", in_out="INPUT"), interface.new_socket(name="Image", in_out="OUTPUT")):
            color_socket = data.Snapshot.of(type(socket), {("socket_type",): bpy.types.NodeSocketColor.__name__})
            _ok(color_socket.apply(socket).outcome)
        source = tree.nodes.new("NodeGroupInput")
        exposure = tree.nodes.new("CompositorNodeExposure")
        stops = exposure.inputs["Exposure"]
        assert isinstance(stops, bpy.types.NodeSocketFloat)
        stops.default_value = 1
        sink = tree.nodes.new("CompositorNodeOutputFile")
        assert isinstance(sink, bpy.types.CompositorNodeOutputFile)
        sink.directory = str(self.artifacts / "composite")
        sink.file_name = "result_####"
        format_ = sink.format
        assert format_ is not None
        format_.media_type = "IMAGE"
        format_.file_format = "OPEN_EXR"
        format_.color_depth = "32"
        format_.color_mode = "RGBA"
        sink.file_output_items.clear()
        sink.file_output_items.new("RGBA", "Image")
        end = tree.nodes.new("NodeGroupOutput")
        tree.links.new(source.outputs["Image"], exposure.inputs["Image"])
        inputs = sink.inputs
        assert inputs is not None
        tree.links.new(exposure.outputs["Image"], inputs[0])
        tree.links.new(exposure.outputs["Image"], end.inputs["Image"])
        entry = self.scene.compositor_effects.new(tree.name)
        entry.node_group = tree
        entry.enable_for_render = True

    # --- [DELIVERY]

    def verified(self, source: Path, temporal: Path) -> None:
        """Check scene-linear composited pixels at the authored motion witness."""
        composite = self.artifacts / "composite"
        assert {path.name for path in composite.iterdir() if path.is_dir()} == {temporal.stem}
        for folder, version, values in ((composite, 4, tuple(_MOTION[frame - 1][2] for frame in _DELIVERY)), (composite / temporal.stem, 5, (0.261875, 0.491875, 0.422975, 0.2456, 0.631875))):
            outputs = tuple(sorted(folder.glob("*.exr")))
            assert len(outputs) == len(_DELIVERY), outputs
            assert (self.artifacts / source.stem / f"v{version:03}").is_dir()
            for path, frame, expected in zip(outputs, _DELIVERY, values, strict=True):
                x, y, _ = _MOTION[frame - 1]
                actual = self.pixel(path, x, y)
                wanted = (2 * expected, 2 * expected, 2 * expected, 1.0)
                try:
                    np.testing.assert_allclose(actual, wanted, rtol=0, atol=0.004, err_msg=f"{path}, frame {frame}")
                except AssertionError as error:
                    difference = tuple(rendered - reference for rendered, reference in zip(actual, wanted))
                    channel = max(range(len(difference)), key=lambda index: abs(difference[index]), default=None)
                    report = self.artifacts / f"pixel-failure-v{version}-{frame}.json"
                    report.write_bytes(
                        msgspec.json.encode({"file": str(path), "frame": frame, "worst_coordinate": (x, 63 - y, channel), "actual": actual, "expected": wanted, "actual_minus_expected": difference})
                    )
                    error.add_note(f"Pixel evidence at {report}")
                    raise

    @staticmethod
    def pixel(path: Path, x: int, y: int) -> tuple[float, ...]:
        assert path.is_file(), path
        with closing(OpenImageIO.ImageInput.open(str(path))) as image:
            values = image.read_image(format=OpenImageIO.FLOAT)
            assert isinstance(values, np.ndarray), path
            pixel = values[63 - y, x]
            return tuple(map(float, pixel))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _command(arguments: tuple[str, ...]) -> tuple[str, ...]:
    return (arguments[0], "--offline-mode", *arguments[1:])


def _ok[T](outcome: Result[T, object]) -> T:
    assert isinstance(outcome, Ok), outcome
    return outcome.ok


# --- [COMPOSITION] ----------------------------------------------------------------------


def run(addon: ModuleType, artifacts: Path) -> None:
    """Exercise preparation, cancellation, receipt repair, and resumed sparse delivery."""
    renders = import_module(f"{addon.__name__}.render.renders")
    extension = import_module(f"{addon.__name__}.rasm.extension.data")
    render = import_module(f"{addon.__name__}.rasm.extension.render")
    identity = _ok(extension.Identity.read(addon.__name__))
    plans = import_module(f"{addon.__name__}.rasm.extension.render._sessions.plans")
    rendering = import_module(f"{addon.__name__}.rasm.rendering")
    records = import_module(f"{addon.__name__}.rasm.records")
    scene = bpy.context.scene
    assert scene is not None
    layer = bpy.context.view_layer
    assert layer is not None
    scene.frame_start, scene.frame_end, scene.frame_step = 1, 10, 2
    cycles = extension.Snapshot.of(bpy.types.Scene, {("render", "engine"): "CYCLES", ("cycles", "samples"): 1, ("cycles", "use_denoising"): False})
    _ok(cycles.apply(scene).outcome)
    scene.render.resolution_x = scene.render.resolution_y = 64
    scene.render.resolution_percentage = 100
    scene.render.film_transparent = True
    scene.view_layers.new("Unused").use = False
    layer.use_pass_vector = False
    proof = _SceneProof(scene, artifacts)
    proof.animate()
    proof.composite(extension)
    scene.frame_set(3, subframe=0.25)
    settings = _ok(renders.temporal_denoise.settings.bound(identity)).struct(scene)
    settings.enabled = True
    settings.value = 1
    settings.max_weight = 0.25
    settings.tolerance = 0.125
    preferences = bpy.context.preferences
    assert preferences is not None
    preferences.filepaths.render_output_directory = str(artifacts)
    source = artifacts / "Motion_001.blend"
    assert bpy.ops.wm.save_as_mainfile(filepath=str(source)) == {"FINISHED"}
    prior = artifacts / source.stem / "v003" / layer.name / "Image" / "0003.exr"
    prior.parent.mkdir(parents=True)
    prior.write_bytes(b"prior delivery")

    queue = next(row for row in renders.rows if isinstance(row, render.QueueRun))
    host = rendering.HostCommands(
        binary=bpy.app.binary_path, folder=str(identity.folder / "runs"), commands={command: identity.identifier(command) for command in rendering.RunCommand}, logs=identity.reports.handler
    )
    queue_preferences = _ok(queue.preference.read(identity))
    queue_preferences.kind = "JobFile"
    queue_preferences.folder = str(artifacts)
    queue_preferences.awake = False
    queue_preferences.shutdown = False
    assert not queue_preferences.shutdown
    assert bpy.ops.wm.save_userpref() == {"FINISHED"}
    domain, operator = identity.name(bpy.types.Operator, queue.dispatching.key).split(".", 1)
    assert getattr(getattr(bpy.ops, domain), operator)(scope="LAYER") == {"FINISHED"}
    assert (scene.frame_current, scene.frame_subframe, layer.use_pass_vector, scene.view_layers["Unused"].use) == (3, 0.25, False, False)
    manager = bpy.context.window_manager
    assert manager is not None
    pending = _ok(queue.record.attachment.bound(identity)).struct(manager).dispatched
    assert isinstance(pending, Some)
    stem = pending.value
    sent_file = records.RecordFile(path=host.path(stem, rendering.RunFile.SENT), decoder=plans.SENT_DECODER)
    refused_file = records.RecordFile(path=host.path(stem, rendering.RunFile.REFUSED), decoder=plans.REFUSED_DECODER)

    async def prepared() -> None:
        with anyio.fail_after(60):
            while True:
                refused = _ok(refused_file.found())
                assert refused.is_none(), refused
                if _ok(sent_file.found()).is_some():
                    return
                await anyio.sleep(0.01)

    anyio.run(prepared)
    sent = _ok(sent_file.read())
    base, temporal = sent.queue.jobs
    assert temporal.prerequisites == (0,)
    assert tuple(base.frames.numbers) == tuple(temporal.frames.numbers) == _DELIVERY
    assert base.raw_frames == (1, 2, 3, 4, 5, 6, 7, 9, 10)
    assert temporal.raw_source == 0

    job = rendering.Run(queue=sent.issued[0], target=rendering.LocalMachine(retries=0))
    run_key = job.key_for(sent.queue, host).hex()
    progress = records.RecordFile(path=host.path(run_key, rendering.RunFile.PROGRESS), decoder=rendering.PROGRESS_DECODER)
    command = host.argv(rendering.RunCommand.SUPERVISE, job)
    with (artifacts / "interrupted.stdout").open("wb") as output, subprocess.Popen(_command(command), stdout=output, stderr=subprocess.STDOUT) as supervisor:
        deadline = time.monotonic() + 60

        async def interrupted() -> None:
            while supervisor.poll() is None and time.monotonic() < deadline:
                observed = _ok(progress.found())
                if isinstance(observed, Some):
                    current = observed.value
                    if tuple((mark.job, mark.frame) for mark in current.marks) == tuple((0, frame) for frame in _DELIVERY):
                        _ok(rendering.supervision.stop(current))
                        return
                await anyio.sleep(0.01)
            raise AssertionError((progress.found(), (artifacts / "interrupted.stdout").read_text(encoding="utf-8")))

        try:
            anyio.run(interrupted)
            assert supervisor.wait(timeout=15) == 0
        finally:
            if supervisor.poll() is None:
                supervisor.kill()

    cancelled = _ok(progress.read())
    assert cancelled.ending is rendering.Ending.CANCELLED
    assert tuple((mark.job, mark.frame) for mark in cancelled.marks) == tuple((0, frame) for frame in _DELIVERY)
    receipts = base.raw_path
    saved = {int(path.stem.rpartition("-")[0]): path for path in receipts.glob("*/*.exr")}
    assert tuple(sorted(saved)) == _DELIVERY
    saved[3].write_bytes(saved[1].read_bytes())
    saved[5].write_bytes(b"interrupted native receipt")
    with (artifacts / "resumed.stdout").open("wb") as output:
        resumed = subprocess.run(_command(command), stdout=output, stderr=subprocess.STDOUT, check=False, timeout=120)
    assert resumed.returncode == 0, (artifacts / "resumed.stdout").read_text(encoding="utf-8")
    done = _ok(progress.read())
    assert done.ending is rendering.Ending.SUCCEEDED
    assert done.marks[: len(cancelled.marks)] == cancelled.marks
    assert tuple((mark.job, mark.frame) for mark in done.marks) == tuple((part, frame) for part in range(2) for frame in _DELIVERY)
    assert not receipts.exists()
    log = identity.reports.logs / f"{identity.identifier(rendering.RunCommand.RENDER)}.log"
    native_frames = tuple(
        frame for record in msgspec.json.Decoder(_CaptureRecord).decode_lines(log.read_bytes()) if record.body == "Temporal source captured" if isinstance(frame := record.attributes.get("frame"), int)
    )
    assert tuple(sorted(native_frames)) == (1, 2, 3, 3, 4, 5, 5, 6, 7, 9, 10), native_frames
    assert prior.read_bytes() == b"prior delivery"

    proof.verified(source, Path(temporal.file))
