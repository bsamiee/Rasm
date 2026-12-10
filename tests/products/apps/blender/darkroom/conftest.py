"""Shared Darkroom extension fixtures, compositor pixel sampler, and temporal motion proof scene."""

from collections.abc import Callable, Iterator, Mapping
from functools import partial
from importlib import import_module
from pathlib import Path
from types import ModuleType, SimpleNamespace

import bpy
from expression import NOTHING, Some
import numpy as np
import numpy.typing as npt
import OpenImageIO
import PyOpenColorIO
import pytest
from rasm_blender_testing.pixels import assert_pixels_close, pixel_at, read_exr

from rasm_testing import settled

# --- [CONSTANTS] ------------------------------------------------------------------------

_MOTION: tuple[tuple[int, int, float], ...] = (
    (30, 30, 0.25),
    (29, 31, 0.30),
    (32, 30, 0.50),
    (34, 34, 0.65),
    (31, 34, 0.35),
    (31, 31, 0.44),
    (34, 29, 0.20),
    (32, 32, 0.30),
    (30, 33, 0.60),
    (33, 32, 0.75),
)
_DELIVERY: tuple[int, ...] = (1, 3, 5, 7, 9)

# --- [OPERATIONS] -----------------------------------------------------------------------


def _offline_command(arguments: tuple[str, ...], /) -> tuple[str, ...]:
    return (arguments[0], "--offline-mode", *arguments[1:])


def _wait_for_sent(host: object, stem: str, darkroom: SimpleNamespace, /, *, timeout: float = 60.0) -> object:
    queues = darkroom.plans.QUEUES[darkroom.identity]
    match queues.preparing:
        case Some((held_stem, process)) if held_stem == stem:
            assert process.wait(timeout=timeout) == 0
            queues.preparing = NOTHING
    refused_file = darkroom.records.RecordFile(path=host.path(stem, darkroom.rendering.RunFile.REFUSED), decoder=darkroom.plans.REFUSED_DECODER)
    refused_record = settled(refused_file.found())
    assert refused_record.is_none(), refused_record
    sent_file = darkroom.records.RecordFile(path=host.path(stem, darkroom.rendering.RunFile.SENT), decoder=darkroom.plans.SENT_DECODER)
    match settled(sent_file.found()):
        case Some(record):
            return record
        case _:
            pytest.fail(f"Preparation for {stem} exited without writing sent record", pytrace=False)


def _stage(
    darkroom: SimpleNamespace,
    scene: bpy.types.Scene,
    plane: npt.NDArray[np.float32],
    values: Mapping[object, object],
    /,
    *,
    precision: object | None = None,
) -> object:
    height, width, channels = plane.shape
    buf = settled(darkroom.imaging.located(plane, OpenImageIO.ImageBuf(OpenImageIO.ImageSpec(width, height, channels, OpenImageIO.FLOAT))))
    raster = darkroom.imaging.Raster(bounds=darkroom.imaging.Region(), shape=(height, width))
    return darkroom.render.Stage(
        identity=darkroom.identity,
        values=values,
        config=PyOpenColorIO.GetCurrentConfig(),
        image=buf,
        rasters=(raster, raster),
        scene=scene,
        precision=darkroom.imaging.Precision() if precision is None else precision,
    )


def _operator(identity: object, key: str, /) -> Callable[..., set[str]]:
    domain, name = identity.name(bpy.types.Operator, key).split(".", 1)
    return getattr(getattr(bpy.ops, domain), name)


def _configure_queue_dispatch(
    darkroom: SimpleNamespace,
    folder: Path,
    *,
    render_output: Path | None = None,
) -> tuple[object, object, object, Callable[..., set[str]]]:
    queue = next(row for row in darkroom.renders.rows if isinstance(row, darkroom.render.QueueRun))
    host = darkroom.rendering.HostCommands(
        binary=bpy.app.binary_path,
        folder=str(darkroom.identity.folder / "runs"),
        commands={command: darkroom.identity.identifier(command) for command in darkroom.rendering.RunCommand},
        logs=darkroom.identity.reports.handler,
    )
    options = settled(queue.preference.read(darkroom.identity))
    options.kind = "JobFile"
    options.folder = str(folder)
    options.awake = False
    options.shutdown = False
    options.topic = ""
    preferences = bpy.context.preferences
    assert preferences is not None
    if render_output is not None:
        preferences.filepaths.render_output_directory = str(render_output)
    assert bpy.ops.wm.save_userpref() == {"FINISHED"}
    manager = bpy.context.window_manager
    assert manager is not None
    receipt = settled(queue.record.attachment.bound(darkroom.identity)).struct(manager)
    return queue, host, receipt, _operator(darkroom.identity, queue.dispatching.key)


def _build_scene_proof(scene: bpy.types.Scene, artifacts: Path) -> SimpleNamespace:
    def configure_cycles(darkroom: SimpleNamespace, *, threads: int | None = None) -> None:
        members: dict[tuple[str, ...], object] = {
            ("render", "engine"): "CYCLES",
            ("cycles", "device"): "CPU",
            ("cycles", "samples"): 1,
            ("cycles", "use_denoising"): False,
        }
        settled(darkroom.data.Snapshot.of(bpy.types.Scene, members).apply(scene).outcome)
        scene.render.resolution_x = scene.render.resolution_y = 64
        scene.render.resolution_percentage = 100
        scene.render.film_transparent = True
        if threads is not None:
            scene.render.threads_mode, scene.render.threads = "FIXED", threads

    def animate() -> bpy.types.Object:
        camera = scene.camera
        assert camera is not None
        optics = camera.data
        assert isinstance(optics, bpy.types.Camera)
        camera.location = (0.0, 0.0, 16.0)
        camera.rotation_euler = (0.0, 0.0, 0.0)
        optics.type = "ORTHO"
        optics.ortho_scale = 64.0
        for frame in (2, 4):
            scene.timeline_markers.new(f"First shot {frame}", frame=frame).camera = camera
        for frame in (8, 9):
            cut = camera.copy()
            assert cut is not None
            scene.collection.objects.link(cut)
            scene.timeline_markers.new(f"Shot {frame}", frame=frame).camera = cut

        bpy.ops.mesh.primitive_plane_add(size=5.0)
        quad = bpy.context.object
        assert quad is not None
        mesh = quad.data
        assert isinstance(mesh, bpy.types.Mesh)
        material = bpy.data.materials.new("Temporal test emission")
        tree = material.node_tree
        assert tree is not None
        tree.nodes.clear()
        output = tree.nodes.new("ShaderNodeOutputMaterial")
        emission = tree.nodes.new("ShaderNodeEmission")
        tree.links.new(emission.outputs[0], output.inputs["Surface"])
        color = emission.inputs["Color"]
        assert isinstance(color, bpy.types.NodeSocketColor)
        mesh.materials.append(material)
        for frame, (x, y, value) in enumerate(_MOTION, start=1):
            quad.location = (x - 31.5, y - 31.5, 0.0)
            quad.keyframe_insert(data_path="location", frame=frame)
            color.default_value = (value, value, value, 1.0)
            color.keyframe_insert(data_path="default_value", frame=frame)
        return quad

    def composite(darkroom: SimpleNamespace) -> None:
        tree = bpy.data.node_groups.new("One stop", "CompositorNodeTree")
        assert tree is not None
        interface = tree.interface
        assert interface is not None
        for socket in (interface.new_socket(name="Image", in_out="INPUT"), interface.new_socket(name="Image", in_out="OUTPUT")):
            settled(darkroom.data.Snapshot.of(type(socket), {("socket_type",): bpy.types.NodeSocketColor.__name__}).apply(socket).outcome)
        source = tree.nodes.new("NodeGroupInput")
        exposure = tree.nodes.new("CompositorNodeExposure")
        stops = exposure.inputs["Exposure"]
        assert isinstance(stops, bpy.types.NodeSocketFloat)
        stops.default_value = 1.0
        sink = tree.nodes.new("CompositorNodeOutputFile")
        assert isinstance(sink, bpy.types.CompositorNodeOutputFile)
        sink.directory = str(artifacts / "composite")
        sink.file_name = "result_####"
        fmt = sink.format
        assert fmt is not None
        fmt.media_type = "IMAGE"
        fmt.file_format = "OPEN_EXR"
        fmt.color_depth = "32"
        fmt.color_mode = "RGBA"
        sink.file_output_items.clear()
        sink.file_output_items.new("RGBA", "Image")
        end = tree.nodes.new("NodeGroupOutput")
        tree.links.new(source.outputs["Image"], exposure.inputs["Image"])
        inputs = sink.inputs
        assert inputs is not None
        tree.links.new(exposure.outputs["Image"], inputs[0])
        tree.links.new(exposure.outputs["Image"], end.inputs["Image"])
        entry = scene.compositor_effects.new(tree.name)
        entry.node_group = tree
        entry.enable_for_render = True

    def verify_delivery(source: Path, temporal: Path) -> None:
        composite_dir = artifacts / "composite"
        assert {path.name for path in composite_dir.iterdir() if path.is_dir()} == {temporal.stem}
        expected_sets = (
            (composite_dir, 4, tuple(_MOTION[frame - 1][2] for frame in _DELIVERY)),
            (composite_dir / temporal.stem, 5, (0.261875, 0.491875, 0.422975, 0.2456, 0.631875)),
        )
        for folder, version, values in expected_sets:
            outputs = tuple(sorted(folder.glob("*.exr")))
            assert len(outputs) == len(_DELIVERY), outputs
            assert (artifacts / source.stem / f"v{version:03}").is_dir()
            for path, frame, expected in zip(outputs, _DELIVERY, values):
                x, y, _ = _MOTION[frame - 1]
                actual = np.asarray(pixel_at(read_exr(path), x, y), dtype=np.float32)
                wanted = np.asarray((2.0 * expected, 2.0 * expected, 2.0 * expected, 1.0), dtype=np.float32)
                assert_pixels_close(actual, wanted, rtol=0.0, atol=0.004, artifacts=artifacts, label=f"v{version}-frame-{frame}")

    return SimpleNamespace(
        scene=scene,
        artifacts=artifacts,
        motion=_MOTION,
        delivery=_DELIVERY,
        configure_cycles=configure_cycles,
        animate=animate,
        composite=composite,
        verify_delivery=verify_delivery,
    )


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(scope="session")
def darkroom(addon: ModuleType) -> SimpleNamespace:
    """Returns the installed Darkroom package, vendored Rasm submodules, and placement/queue helpers for this Blender session."""

    def load(name: str, /) -> ModuleType:
        return import_module(f"{addon.__name__}.{name}")

    data = load("rasm_extension.data")
    identity = settled(data.Identity.read(addon.__name__))
    render = load("rasm_extension.render")
    catalog = load("catalog")

    def place(
        scene: bpy.types.Scene,
        effect: object,
        record: object | None = None,
        *,
        values: Mapping[object, object] | None = None,
    ) -> bpy.types.SceneCompositorEffect:
        chosen = settled(effect.seeded(scene)) if record is None else record
        entry = settled(catalog.chain.placed(identity, scene, effect, render.Entry(record=chosen)))
        if values:
            settled(render.entered(identity, entry, values))
        return entry

    ns = SimpleNamespace(
        addon=addon,
        identity=identity,
        data=data,
        nodes=load("rasm_extension.nodes"),
        render=render,
        plans=load("rasm_extension.render._sessions.plans"),
        records=load("rasm_records"),
        rendering=load("rasm_rendering"),
        imaging=load("rasm_imaging"),
        catalog=catalog,
        renders=load("render.renders"),
        temporal=load("render.temporal"),
        looks=load("color.looks"),
        luts=load("color.luts"),
        response=load("color.response"),
        calibration=load("review.calibration"),
        metering=load("review.metering"),
        results=load("review.results"),
        module=load,
        place=place,
        op=partial(_operator, identity),
        offline_command=_offline_command,
    )
    ns.configure_queue = partial(_configure_queue_dispatch, ns)
    ns.wait_for_sent = lambda host, stem, *, timeout=60.0: _wait_for_sent(host, stem, ns, timeout=timeout)
    ns.stage = partial(_stage, ns)
    return ns


@pytest.fixture
def scene() -> bpy.types.Scene:
    """Returns the active factory-clean Blender scene configured with a perspective camera for compositor sampling."""
    active = bpy.context.scene
    assert active is not None
    if active.camera is None:
        camera_data = bpy.data.cameras.new("TestCamera")
        camera = bpy.data.objects.new("TestCamera", camera_data)
        active.collection.objects.link(camera)
        active.camera = camera
    active.render.use_compositing = True
    return active


@pytest.fixture
def sampler(darkroom: SimpleNamespace, scene: bpy.types.Scene) -> Iterator[Callable[..., npt.NDArray[np.float32]]]:
    """Yields a headless compositor sampler over `PreviewScene` with optional perspective viewpoint and true alpha readback, releasing runtime datablocks on teardown."""
    preview = darkroom.render.PreviewScene()

    def _render_stack(entries: tuple[bpy.types.SceneCompositorEffect, ...], plane: npt.NDArray[np.float32], viewpoint: object | None) -> npt.NDArray[np.float32]:
        contiguous = np.ascontiguousarray(plane, dtype=np.float32)
        if viewpoint is None:
            return settled(preview.sampled(darkroom.identity, scene, entries, contiguous))
        lighting = darkroom.render.PreviewLighting()
        prepared = settled(lighting.prepared())
        stack = darkroom.render.PreviewStack(
            routed=tuple(darkroom.render.RoutedEntry(entry=entry, group=entry.node_group) for entry in entries if entry.node_group is not None)
        )
        staging = darkroom.render.Staging(source=scene, input=contiguous, world=prepared[0], sun=lighting.sun, stack=stack, viewpoint=viewpoint)
        return settled(preview.rendered(darkroom.identity, staging)).plane[..., : contiguous.shape[2]]

    def _alpha_probe_group() -> bpy.types.NodeTree:
        tree = bpy.data.node_groups.new("Alpha Probe", "CompositorNodeTree")
        assert tree is not None
        interface = tree.interface
        assert interface is not None
        for direction in ("INPUT", "OUTPUT"):
            sock = interface.new_socket(name="Image", in_out=direction)
            settled(darkroom.data.Snapshot.of(type(sock), {("socket_type",): bpy.types.NodeSocketColor.__name__}).apply(sock).outcome)
        src = tree.nodes.new("NodeGroupInput")
        sep = tree.nodes.new("CompositorNodeSeparateColor")
        comb = tree.nodes.new("CompositorNodeCombineColor")
        dst = tree.nodes.new("NodeGroupOutput")
        tree.links.new(src.outputs["Image"], sep.inputs["Image"])
        tree.links.new(sep.outputs["Alpha"], comb.inputs["Red"])
        tree.links.new(sep.outputs["Alpha"], comb.inputs["Green"])
        tree.links.new(sep.outputs["Alpha"], comb.inputs["Blue"])
        tree.links.new(comb.outputs["Image"], dst.inputs["Image"])
        return tree

    def run(
        entries: tuple[bpy.types.SceneCompositorEffect, ...],
        plane: npt.NDArray[np.float32],
        /,
        *,
        alpha: bool = False,
        viewpoint: object | None = None,
    ) -> npt.NDArray[np.float32]:
        result = _render_stack(entries, plane, viewpoint).copy()
        if not alpha or plane.shape[2] < 4:
            return result
        probe_tree = _alpha_probe_group()
        probe_entry = scene.compositor_effects.new(probe_tree.name)
        probe_entry.node_group = probe_tree
        try:
            alpha_plane = _render_stack((*entries, probe_entry), plane, viewpoint)
            result[..., 3] = alpha_plane[..., 0]
            return result
        finally:
            scene.compositor_effects.remove(probe_entry)
            bpy.data.node_groups.remove(probe_tree)

    try:
        yield run
    finally:
        held = tuple(block for block, _ in preview.scene.held(darkroom.identity))
        if held:
            bpy.data.batch_remove(ids=held)


@pytest.fixture
def scene_proof(scene: bpy.types.Scene, blender_artifacts: Path) -> SimpleNamespace:
    """Returns a `SceneProof` namespace bound to the active scene and per-test artifact folder."""
    return _build_scene_proof(scene, blender_artifacts)
