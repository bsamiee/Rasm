"""Shared Darkroom extension fixtures, compositor pixel sampler, and temporal motion proof scene."""

from collections.abc import Iterator, Mapping
from contextlib import ExitStack
from functools import partial
from importlib import import_module
from pathlib import Path
import subprocess
import sys
import tomllib
from types import ModuleType, SimpleNamespace

import bpy
from expression import NOTHING, Some
from expression.collections import seq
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


def _stop_process(process: subprocess.Popen[bytes], /, *, timeout: float | None = None) -> None:
    match process.poll():
        case None:
            process.kill()
            process.wait(timeout=timeout)
        case _:
            return


def _wait_for_sent(darkroom: SimpleNamespace, host: HostCommands, stem: str, /, *, timeout: float = 60.0) -> object:
    queues = darkroom.plans.QUEUES[darkroom.identity]
    match queues.preparing:
        case Some((held_stem, process)) if held_stem == stem:
            with ExitStack() as cleanup:
                cleanup.callback(setattr, queues, "preparing", NOTHING)
                cleanup.callback(_stop_process, process)
                assert process.wait(timeout=timeout) == 0
    refused_file = darkroom.records.RecordFile(path=host.path(stem, darkroom.supervision.RunFile.REFUSED), decoder=darkroom.plans.REFUSED_DECODER)
    refused_record = settled(refused_file.found())
    assert refused_record.is_none(), refused_record
    sent_file = darkroom.records.RecordFile(path=host.path(stem, darkroom.supervision.RunFile.SENT), decoder=darkroom.plans.SENT_DECODER)
    match settled(sent_file.found()):
        case Some(record):
            return record
        case _:
            pytest.fail(f"Preparation for {stem} exited without writing sent record", pytrace=False)


def _stage(
    darkroom: SimpleNamespace, config: PyOpenColorIO.Config, scene: bpy.types.Scene, plane: NDArray[numpy.float32], values: Mapping[object, object], /, *, precision: object | None = None
) -> object:
    height, width, channels = plane.shape
    buf = settled(darkroom.buffers.located(plane, OpenImageIO.ImageBuf(OpenImageIO.ImageSpec(width, height, channels, OpenImageIO.FLOAT))))
    raster = darkroom.frames.Raster(bounds=darkroom.frames.Region(), shape=(height, width))
    return darkroom.render.Stage(
        identity=darkroom.identity, values=values, config=config, image=buf, rasters=(raster, raster), scene=scene, precision=darkroom.integration.Precision() if precision is None else precision
    )


def _configure_queue_dispatch(darkroom: SimpleNamespace, folder: Path, *, render_output: Path | None = None) -> tuple[object, object, str]:
    queue = next(row for row in darkroom.renders.rows if isinstance(row, darkroom.render.QueueRun))
    dispatcher = settled(queue.bound(darkroom.identity))
    options = settled(queue.preference.read(darkroom.identity))
    options.kind, options.folder, options.awake, options.shutdown, options.topic = "JobFile", str(folder), False, False, ""
    preferences = bpy.context.preferences
    assert preferences is not None
    match render_output:
        case Path():
            preferences.filepaths.render_output_directory = str(render_output)
        case None:
            pass
    assert bpy.ops.wm.save_userpref() == {"FINISHED"}
    manager = bpy.context.window_manager
    assert manager is not None
    receipt = settled(queue.record.attachment.bound(darkroom.identity)).struct(manager)
    return dispatcher.host, receipt, queue.dispatching.key


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(scope="session")
def darkroom(addon: ModuleType, identity: object, ocio_config: PyOpenColorIO.Config) -> SimpleNamespace:
    """Returns the installed Darkroom package, vendored Rasm submodules, and placement/queue helpers for this Blender session."""

    def load(name: str, /) -> ModuleType:
        return import_module(f"{addon.__name__}.{name}")

    installed = Path(addon.__file__ or "").resolve().parent
    origins = tomllib.loads((installed / "vendored-imports.toml").read_text(encoding="utf-8"))
    assert {"rasm.blender", "rasm.imaging", "rasm.records", "rasm.rendering", "rasm.telemetry"} <= origins.keys()
    assert {name: Path(load(name).__file__ or "").resolve() for name in origins} == {name: installed / origin for name, origin in origins.items()}

    workspace = Path(__file__).resolve().parents[5] / "libs/python/blender/pyproject.toml"
    pins = dict(pin.lower().split("==", 1) for pin in tomllib.loads(workspace.read_text(encoding="utf-8"))["tool"]["uv"]["constraint-dependencies"])
    host_python = Path(sys.base_prefix).resolve()
    modules = {"numpy": numpy, "opencolorio": PyOpenColorIO, "openimageio": OpenImageIO}
    assert all(Path(module.__file__).resolve().is_relative_to(host_python) for module in modules.values())
    assert {name: module.__version__ for name, module in modules.items()} == {name: pins[name] for name in modules}

    data = load("rasm.blender.data")
    render = load("rasm.blender.render")
    catalog = load("catalog")

    def place(scene: bpy.types.Scene, effect: CompositorEffect, record: CompositorRecord | None = None, *, values: Mapping[object, object] | None = None) -> bpy.types.SceneCompositorEffect:
        chosen = settled(effect.seeded(scene)) if record is None else record
        entry = settled(catalog.chain.placed(identity, scene, effect, render.Entry(record=chosen)))
        assert isinstance(entry, bpy.types.SceneCompositorEffect)
        match values:
            case None:
                pass
            case _:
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
        processors=load("rasm.imaging.color.processors"),
        calibration=load("rasm.imaging.color.calibration"),
        buffers=load("rasm.imaging.files.buffers"),
        images=load("rasm.imaging.files.images"),
        frames=load("rasm.imaging.geometry.frames"),
        integration=load("rasm.imaging.sampling.integration"),
        color_luts=load("rasm.imaging.color.luts"),
        queue=load("rasm.rendering.batch.queue"),
        supervision=load("rasm.rendering.batch.supervision"),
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
        stop_process=_stop_process,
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
    scene, artifacts = camera_scene, blender_artifacts

    def animate() -> bpy.types.Object:
        camera = scene.camera
        assert camera is not None
        optics = camera.data
        assert isinstance(optics, bpy.types.Camera)
        camera.location = (0.0, 0.0, 16.0)
        camera.rotation_euler = (0.0, 0.0, 0.0)
        optics.type = "ORTHO"
        optics.ortho_scale = 64.0

        def shot(frame: int, label: str, held: bpy.types.Object) -> None:
            scene.timeline_markers.new(f"{label} {frame}", frame=frame).camera = held

        def cut() -> bpy.types.Object:
            held = camera.copy()
            assert held is not None
            scene.collection.objects.link(held)
            return held

        seq.iter(lambda frame: shot(frame, "First shot", camera))((2, 4))
        seq.iter(lambda frame: shot(frame, "Shot", cut()))((8, 9))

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

        def keyframe(sample: tuple[int, tuple[int, int, float]]) -> None:
            frame, (x, y, value) = sample
            quad.location = (x - 31.5, y - 31.5, 0.0)
            quad.keyframe_insert(data_path="location", frame=frame)
            color.default_value = (value, value, value, 1.0)
            color.keyframe_insert(data_path="default_value", frame=frame)

        seq.iter(keyframe)(enumerate(_MOTION, start=1))
        return quad

    def verify_delivery(source: Path, temporal: Path) -> None:
        composite_dir = artifacts / "composite"
        assert {path.name for path in composite_dir.iterdir() if path.is_dir()} == {temporal.stem}
        expected_sets = ((composite_dir, 4, tuple(_MOTION[frame - 1][2] for frame in _DELIVERY)), (composite_dir / temporal.stem, 5, (0.261875, 0.491875, 0.422975, 0.2456, 0.631875)))
        deliveries = tuple((version, tuple(sorted(folder.glob("*.exr"))), values) for folder, version, values in expected_sets)
        assert all(len(outputs) == len(_DELIVERY) for _, outputs, _ in deliveries), deliveries
        assert all((artifacts / source.stem / f"v{version:03}").is_dir() for version, _, _ in deliveries)

        def verify_frame(proof: tuple[int, Path, int, float]) -> None:
            version, path, frame, expected = proof
            x, y, _ = _MOTION[frame - 1]
            actual = numpy.asarray(pixel_at(read_exr(path), x, y), dtype=numpy.float32)
            wanted = numpy.asarray((2.0 * expected, 2.0 * expected, 2.0 * expected, 1.0), dtype=numpy.float32)
            assert_pixels_close(actual, wanted, rtol=0.0, atol=0.004, artifacts=artifacts, label=f"v{version}-frame-{frame}")

        seq.iter(verify_frame)((version, path, frame, value) for version, outputs, values in deliveries for path, frame, value in zip(outputs, _DELIVERY, values, strict=True))

    return SimpleNamespace(delivery=_DELIVERY, animate=animate, verify_delivery=verify_delivery)
