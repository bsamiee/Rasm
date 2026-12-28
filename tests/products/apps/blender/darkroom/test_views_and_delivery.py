"""A building with a view for each camera: its shared model and lights, the grade it takes from another view, and the files its renders are delivered as."""

from pathlib import Path

import bpy
from expression import Some
import OpenImageIO
import pytest

from rasm.addons.addon import Addon
from rasm.blender_host.compositing import EffectPlacement
from rasm.blender_host.plugin import Extension
from rasm.blender_host.scenes import emission_plane, use_cycles
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.writes import write
from rasm.render.capture.frames import source_file
from rasm.render.execution.render import RenderCall
from rasm.testing.outcomes import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def camera_name(scene: bpy.types.Scene) -> str:
    """Names the camera a view renders."""
    assert scene.camera is not None
    return scene.camera.name


def views_of(extension: Extension, addon: Addon, scene: bpy.types.Scene, cameras: int) -> tuple[bpy.types.Scene, ...]:
    """Adds cameras to a scene until it has the number asked for, and gives each a view."""
    for index in range(1, cameras):
        scene.collection.objects.link(bpy.data.objects.new(f"Camera {index:02}", bpy.data.cameras.new(f"Camera {index:02}")))
    views = extension.module("views")
    assert settled(call_operator(addon.name(bpy.types.Operator, views.set_up_views.key), {})) == {"FINISHED"}
    listed: tuple[bpy.types.Scene, ...] = settled(views.listed(addon, bpy.context))
    return listed


# --- [TESTS] ----------------------------------------------------------------------------


def test_a_grade_copied_again_keeps_the_three_views_corrected_since(extension: Extension, addon: Addon, place_effect: EffectPlacement, camera_scene: bpy.types.Scene) -> None:
    """Twelve cameras share a lamp, and take a grade twice. Three of them were corrected between the copies and stay as they were."""
    exposure = extension.module("rasm.compositing.effects.color.exposure")
    lamp = bpy.data.objects.new("Evening", bpy.data.lights.new("Evening", "SUN"))
    camera_scene.collection.objects.link(lamp)
    graded = place_effect(camera_scene, exposure.exposure, values={"stops": 1.0})

    scenes = views_of(extension, addon, camera_scene, 12)
    assert len({scene.camera for scene in scenes}) == len(scenes) == 12
    assert all(scene.objects.get(lamp.name) == lamp for scene in scenes)

    others = tuple(scene for scene in scenes if scene != camera_scene)
    corrected = dict(zip(others[:3], (0.25, 1.5, -1.0), strict=True))
    for scene, stops in corrected.items():
        (placed,) = place_effect.on(scene).entries(exposure.exposure)
        settled(placed.enter({"stops": stops}))

    settled(place_effect.held(graded).enter({"stops": 2.0}))
    assert settled(call_operator(addon.name(bpy.types.Operator, extension.module("views").copy_grade.key), {})) == {"FINISHED"}
    held = {scene.name: settled(placed.read()).record.stops for scene in scenes for placed in place_effect.on(scene).entries(exposure.exposure)}
    assert held == pytest.approx({scene.name: corrected.get(scene, 2.0) for scene in scenes}, abs=1e-5)


def test_each_view_shows_its_own_render_and_is_delivered_for_print_and_web(extension: Extension, addon: Addon, camera_scene: bpy.types.Scene, tmp_path: Path, render_output_directory: Path) -> None:
    """Two views of one lit wall are rendered. Each comes up in the editor with its view, and is written as a 16-bit TIFF and a smaller 8-bit JPEG."""
    views, delivery = extension.module("views"), extension.module("render.export").delivery
    camera = camera_scene.camera
    assert camera is not None
    camera.location.z = 6.0
    _, emitter = emission_plane(camera_scene, size=40.0, name="Wall")
    emitter.default_value = (0.18, 0.18, 0.18, 1.0)
    use_cycles(camera_scene, resolution=(64, 48))
    settled(write(camera_scene.view_settings, {"view_transform": "Standard"}))
    assert bpy.ops.wm.save_as_mainfile(filepath=str(tmp_path / "building.blend")) == {"FINISHED"}
    scenes = views_of(extension, addon, camera_scene, 2)
    bpy.data.objects["Camera 01"].location.z = 3.0

    manager = bpy.context.window_manager
    assert manager is not None
    window = manager.windows[0]
    area = max(window.screen.areas, key=lambda entry: entry.width * entry.height)
    area.type = "IMAGE_EDITOR"
    editor = area.spaces.active
    assert isinstance(editor, bpy.types.SpaceImageEditor)
    render, request = extension.module("catalog").effect_chain.render, extension.vendored(RenderCall)()
    renders = extension.module("rasm.render.capture.results").RENDERS[addon]
    with bpy.context.temp_override(window=window, area=area):
        for scene in scenes:
            settled(render.render(scene, request, namespace=addon.manifest.id, finished=renders.delivery(scene)))
        editor.image = camera_scene.render_image
        for scene in reversed(scenes):
            window.scene = scene
            settled(views.HISTORY[addon].follow())
            assert views.HISTORY[addon].shown(bpy.context).map(lambda shown: shown.origin.camera_name) == Some(camera_name(scene))

    assert settled(call_operator(addon.name(bpy.types.Operator, delivery.starting.key), {})) == {"FINISHED"}
    settings = settled(delivery.settings(addon))
    (at,) = (index for index, row in enumerate(settings.deliverables) if row.name == "Web")
    settings.active, settings.deliverables[at].longest_side = at, 32
    proofed = settled(extension.module("review").proof.destination(addon, camera_scene))
    assert proofed.map(lambda held: (held[0], held[1].name)) == Some(("sRGB", "UINT8"))
    paths = tuple(settled(deliver()) for deliver in settled(delivery.files(addon, settled(views.rendered(addon, bpy.context)))))
    assert all(path.is_relative_to(render_output_directory) for path in paths)
    files = {(path.parent.name, path.stem): OpenImageIO.ImageBuf(str(path)) for path in paths}
    assert files.keys() == {(name, camera_name(scene)) for name in ("Print", "Web") for scene in scenes}
    for (name, _), file in files.items():
        spec, pixels = file.spec(), file.get_pixels(OpenImageIO.FLOAT)
        assert pixels is not None
        assert (file.file_format_name, spec.format.basetype, (spec.width, spec.height)) == {"Print": ("tiff", OpenImageIO.UINT16, (64, 48)), "Web": ("jpeg", OpenImageIO.UINT8, (32, 24))}[name]
        assert pixels[..., :3] == pytest.approx(0.4614, abs=0.01), name


def test_a_queued_render_is_delivered_and_one_started_by_a_script_is_not(extension: Extension, addon: Addon, camera_scene: bpy.types.Scene, tmp_path: Path, render_output_directory: Path) -> None:
    """The queue names the file a scene was copied from on the scene it renders. A render without that name writes no deliverable."""
    views, delivery = extension.module("views"), extension.module("render.export").delivery
    use_cycles(camera_scene, resolution=(8, 8))
    camera_scene.frame_end = camera_scene.frame_start
    source = tmp_path / "building.blend"
    assert bpy.ops.wm.save_as_mainfile(filepath=str(source)) == {"FINISHED"}
    finished = extension.module("rasm.render.capture.results").RENDERS[addon].delivery(camera_scene)
    settled(extension.module("catalog").effect_chain.render.render(camera_scene, extension.vendored(RenderCall)(), namespace=addon.manifest.id, finished=finished))
    (stored,) = views.HISTORY[addon].latest(camera_scene).to_list()
    finished = settled(views.HISTORY[addon].finished(stored).opened())
    assert settled(call_operator(addon.name(bpy.types.Operator, delivery.starting.key), {})) == {"FINISHED"}

    def delivered() -> set[tuple[str, str]]:
        settled(settled(delivery.queued(addon, camera_scene, finished.config))(finished))
        return {(path.parent.name, path.name) for path in render_output_directory.rglob("*") if path.is_file()}

    assert delivered() == set()
    settled(extension.vendored(source_file)(addon.manifest.id).write(camera_scene, str(source)))
    assert delivered() == {("Print", "Camera.tif"), ("Web", "Camera.jpg")}
