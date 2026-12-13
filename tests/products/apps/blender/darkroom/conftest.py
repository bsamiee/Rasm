"""Shared Darkroom extension fixtures, compositor pixel sampler, and temporal motion proof scene."""

from collections.abc import Iterator, Mapping
from functools import partial
from importlib import import_module
from pathlib import Path
import sys
import tomllib
from types import ModuleType, SimpleNamespace

import bpy
from expression import NOTHING, Some
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO
import pytest

from rasm.blender.render import CompositorEffect, CompositorRecord
from rasm.blender_host.pixels import assert_pixels_close, pixel_at, read_exr
from rasm.blender_host.plugin import preview_sampler, PreviewSampler
from rasm.rendering.batch.supervision import HostCommands
from rasm.testing import settled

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


def _wait_for_sent(darkroom: SimpleNamespace, host: HostCommands, stem: str, /, *, timeout: float = 60.0) -> object:
    queues = darkroom.plans.QUEUES[darkroom.identity]
    match queues.preparing:
        case Some((held_stem, process)) if held_stem == stem:
            try:
                assert process.wait(timeout=timeout) == 0
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait()
                queues.preparing = NOTHING
    refused_file = darkroom.records.RecordFile(path=host.path(stem, darkroom.module("rasm.rendering.batch.supervision").RunFile.REFUSED), decoder=darkroom.plans.REFUSED_DECODER)
    refused_record = settled(refused_file.found())
    assert refused_record.is_none(), refused_record
    sent_file = darkroom.records.RecordFile(path=host.path(stem, darkroom.module("rasm.rendering.batch.supervision").RunFile.SENT), decoder=darkroom.plans.SENT_DECODER)
    match settled(sent_file.found()):
        case Some(record):
            return record
        case _:
            pytest.fail(f"Preparation for {stem} exited without writing sent record", pytrace=False)


def _stage(
    darkroom: SimpleNamespace, config: PyOpenColorIO.Config, scene: bpy.types.Scene, plane: NDArray[numpy.float32], values: Mapping[object, object], /, *, precision: object | None = None
) -> object:
    height, width, channels = plane.shape
    buf = settled(darkroom.module("rasm.imaging.files.buffers").located(plane, OpenImageIO.ImageBuf(OpenImageIO.ImageSpec(width, height, channels, OpenImageIO.FLOAT))))
    raster = darkroom.module("rasm.imaging.geometry.frames").Raster(bounds=darkroom.module("rasm.imaging.geometry.frames").Region(), shape=(height, width))
    return darkroom.render.Stage(
        identity=darkroom.identity,
        values=values,
        config=config,
        image=buf,
        rasters=(raster, raster),
        scene=scene,
        precision=darkroom.module("rasm.imaging.sampling.integration").Precision() if precision is None else precision,
    )


def _configure_queue_dispatch(darkroom: SimpleNamespace, folder: Path, *, render_output: Path | None = None) -> tuple[object, object, str]:
    queue = next(row for row in darkroom.renders.rows if isinstance(row, darkroom.render.QueueRun))
    dispatcher = settled(queue.bound(darkroom.identity))
    options = settled(queue.preference.read(darkroom.identity))
    options.kind, options.folder, options.awake, options.shutdown, options.topic = "JobFile", str(folder), False, False, ""
    preferences = bpy.context.preferences
    assert preferences is not None
    if render_output is not None:
        preferences.filepaths.render_output_directory = str(render_output)
    assert bpy.ops.wm.save_userpref() == {"FINISHED"}
    manager = bpy.context.window_manager
    assert manager is not None
    receipt = settled(queue.record.attachment.bound(darkroom.identity)).struct(manager)
    return dispatcher.host, receipt, queue.dispatching.key


def _build_scene_proof(scene: bpy.types.Scene, artifacts: Path) -> SimpleNamespace:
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

    def verify_delivery(source: Path, temporal: Path) -> None:
        composite_dir = artifacts / "composite"
        assert {path.name for path in composite_dir.iterdir() if path.is_dir()} == {temporal.stem}
        expected_sets = ((composite_dir, 4, tuple(_MOTION[frame - 1][2] for frame in _DELIVERY)), (composite_dir / temporal.stem, 5, (0.261875, 0.491875, 0.422975, 0.2456, 0.631875)))
        for folder, version, values in expected_sets:
            outputs = tuple(sorted(folder.glob("*.exr")))
            assert len(outputs) == len(_DELIVERY), outputs
            assert (artifacts / source.stem / f"v{version:03}").is_dir()
            for path, frame, expected in zip(outputs, _DELIVERY, values):
                x, y, _ = _MOTION[frame - 1]
                actual = numpy.asarray(pixel_at(read_exr(path), x, y), dtype=numpy.float32)
                wanted = numpy.asarray((2.0 * expected, 2.0 * expected, 2.0 * expected, 1.0), dtype=numpy.float32)
                assert_pixels_close(actual, wanted, rtol=0.0, atol=0.004, artifacts=artifacts, label=f"v{version}-frame-{frame}")

    return SimpleNamespace(delivery=_DELIVERY, animate=animate, verify_delivery=verify_delivery)


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(scope="session")
def darkroom(addon: ModuleType, identity: object, ocio_config: PyOpenColorIO.Config) -> SimpleNamespace:
    """Returns the installed Darkroom package, vendored Rasm submodules, and placement/queue helpers for this Blender session."""

    def load(name: str, /) -> ModuleType:
        return import_module(f"{addon.__name__}.{name}")

    installed = Path(addon.__file__ or "").resolve().parent
    origins = tomllib.loads((installed / "vendored-imports.toml").read_text(encoding="utf-8"))
    assert {"rasm.blender", "rasm.imaging", "rasm.records", "rasm.rendering", "rasm.telemetry"} <= origins.keys()
    for name, origin in origins.items():
        assert Path(load(name).__file__ or "").resolve() == installed / origin

    workspace = Path(__file__).resolve().parents[5] / "libs/python/blender/pyproject.toml"
    pins = dict(pin.lower().split("==", 1) for pin in tomllib.loads(workspace.read_text(encoding="utf-8"))["tool"]["uv"]["constraint-dependencies"])
    host_python = Path(sys.base_prefix).resolve()
    for distribution, module in (("numpy", numpy), ("opencolorio", PyOpenColorIO), ("openimageio", OpenImageIO)):
        assert Path(module.__file__).resolve().is_relative_to(host_python)
        assert module.__version__ == pins[distribution]

    data = load("rasm.blender.data")
    render = load("rasm.blender.render")
    catalog = load("catalog")

    def place(scene: bpy.types.Scene, effect: CompositorEffect, record: CompositorRecord | None = None, *, values: Mapping[object, object] | None = None) -> bpy.types.SceneCompositorEffect:
        chosen = settled(effect.seeded(scene)) if record is None else record
        entry = settled(catalog.chain.placed(identity, scene, effect, render.Entry(record=chosen)))
        assert isinstance(entry, bpy.types.SceneCompositorEffect)
        if values is not None:
            settled(render.entered(identity, entry, values))
        return entry

    ns = SimpleNamespace(
        addon=addon,
        identity=identity,
        data=data,
        nodes=load("rasm.blender.nodes"),
        render=render,
        plans=load("rasm.blender.render._sessions.plans"),
        records=load("rasm.records"),
        catalog=catalog,
        renders=load("render.renders"),
        temporal=load("render.temporal"),
        looks=load("color.looks"),
        luts=load("color.luts"),
        response=load("color.response"),
        metering=load("review.metering"),
        results=load("review.results"),
        module=load,
        place=place,
    )
    ns.configure_queue = partial(_configure_queue_dispatch, ns)
    ns.wait_for_sent = partial(_wait_for_sent, ns)
    ns.stage = partial(_stage, ns, ocio_config)
    return ns


@pytest.fixture
def sampler(darkroom: SimpleNamespace, camera_scene: bpy.types.Scene) -> Iterator[PreviewSampler]:
    """Runs the installed extension's vendored preview service."""
    with preview_sampler(darkroom.identity, camera_scene, render_module=darkroom.render) as active:
        yield active


@pytest.fixture
def scene_proof(camera_scene: bpy.types.Scene, blender_artifacts: Path) -> SimpleNamespace:
    """Returns a `SceneProof` namespace bound to the active scene and per-test artifact folder."""
    return _build_scene_proof(camera_scene, blender_artifacts)
