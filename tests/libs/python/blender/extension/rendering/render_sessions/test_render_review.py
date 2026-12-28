"""Keep preview invalidation, stored renders, and calibration tied to their inputs."""

import datetime
from pathlib import Path

import bpy
from expression import Error, NOTHING, Ok, Some
import numpy
import OpenImageIO
import PyOpenColorIO
from rasm.addons.lifecycle.identity import Identity
from rasm.blender_host.plugin import Registered
from rasm.datablocks.snapshots.records import Snapshot
from rasm.editors.elements.preferences import PreferencesPage
from rasm.rasters.color.charts import PublishedChart
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.images import emitted, Subimage
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import Outcome, Reason
from rasm.render_sessions.calibration.charts import Aim, ChartCalibration
from rasm.render_sessions.calibration.editing import ChartEditing
from rasm.render_sessions.calibration.patches import Charting, PlacedChart
from rasm.render_sessions.capture.frames import CompletedRender
from rasm.render_sessions.previews.fingerprints import content_fingerprint
from rasm.render_sessions.previews.pending import PendingPreviews, PreviewJob, PreviewPriority
from rasm.render_sessions.previews.revisions import SceneRevisions
from rasm.render_sessions.review.history import RenderHistory
from rasm.render_sessions.review.tone_response import compositing_log_window, DEFAULT_TONE_WINDOW
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_fingerprinted_determinism_invalidation_and_transient_or_filepath_nothing(scene: bpy.types.Scene, tmp_path: Path) -> None:
    """Hash render inputs through the selected modifier and exclude uncached sources."""
    mesh = bpy.data.meshes.new("HashMesh")
    mesh.from_pydata([(0.0, 0.0, 0.0), (1.0, 0.0, 0.0), (0.0, 1.0, 0.0)], [], [(0, 1, 2)])
    mesh.update()
    original = settled(content_fingerprint(mesh)).value
    assert settled(content_fingerprint(mesh)) == Some(original)

    mesh.vertices[0].co.z = 0.5
    mesh.update()
    assert settled(content_fingerprint(mesh)).value != original
    mesh.vertices[0].co.z = 0.0
    mesh.update()
    assert settled(content_fingerprint(mesh)) == Some(original)

    obj = bpy.data.objects.new("HashObj", mesh)
    scene.collection.objects.link(obj)
    obj.vertex_groups.new(name="Weights").add([0], 0.75, "REPLACE")
    bevel = obj.modifiers.new(name="Bevel", type="BEVEL")
    assert isinstance(bevel, bpy.types.BevelModifier)
    bevel.width = 0.1
    subsurf = obj.modifiers.new(name="Subsurf", type="SUBSURF")
    assert isinstance(subsurf, bpy.types.SubsurfModifier)
    subsurf.levels = 1
    shell = obj.modifiers.new(name="Shell", type="SOLIDIFY")
    assert isinstance(shell, bpy.types.SolidifyModifier)
    shell.thickness = 0.125
    through_subsurf = settled(content_fingerprint(obj, before_modifier=Some(subsurf.name)))
    evaluated = settled(content_fingerprint(obj))
    shell.thickness = 0.375
    assert settled(content_fingerprint(obj, before_modifier=Some(subsurf.name))) == through_subsurf
    assert settled(content_fingerprint(obj)) != evaluated
    bevel.width = 0.25
    assert settled(content_fingerprint(obj, before_modifier=Some(subsurf.name))) != through_subsurf
    bevel.width = 0.1
    subsurf.levels = 2
    assert settled(content_fingerprint(obj, before_modifier=Some(subsurf.name))) != through_subsurf

    tree = bpy.data.node_groups.new("HashTree", "CompositorNodeTree")
    assert tree is not None
    math_node = tree.nodes.new("ShaderNodeMath")
    val_in = math_node.inputs[0]
    assert isinstance(val_in, bpy.types.NodeSocketFloat)
    val_in.default_value = 1.0
    nodes = settled(content_fingerprint(tree)).value
    val_in.default_value = 2.0
    assert settled(content_fingerprint(tree)).value != nodes

    img = bpy.data.images.new("HashImg", width=2, height=2, alpha=True, float_buffer=True)
    img.pixels.foreach_set(memoryview(numpy.full(16, 0.25, dtype=numpy.float32)))
    pixels = settled(content_fingerprint(img)).value
    img.pixels.foreach_set(memoryview(numpy.full(16, 0.75, dtype=numpy.float32)))
    assert settled(content_fingerprint(img)).value != pixels

    seq_img = bpy.data.images.new("SeqImg", width=2, height=2)
    seq_img.source = "SEQUENCE"
    assert settled(content_fingerprint(seq_img)) == NOTHING

    mat = bpy.data.materials.new("FilePathMat")
    assert mat.node_tree is not None
    script_node = mat.node_tree.nodes.new("ShaderNodeScript")
    assert isinstance(script_node, bpy.types.ShaderNodeScript)
    script_node.mode = "EXTERNAL"
    script_node.filepath = str(tmp_path / "external_shader.osl")
    assert settled(content_fingerprint(mat.node_tree)) == NOTHING


def test_render_history_deduplicates_identical_renders_and_isolates_selected(registered: Registered, tmp_path: Path, ocio_config: PyOpenColorIO.Config) -> None:
    """Reuse identical render bytes while distinguishing stable metadata and changed pixels."""
    history = RenderHistory()
    active = registered((PreferencesPage(), history))
    linear = ocio_config.getColorSpace(PyOpenColorIO.ROLE_SCENE_LINEAR).getName()
    view = DisplayView(display=ocio_config.getDefaultDisplay(), view=ocio_config.getDefaultView(ocio_config.getDefaultDisplay()))

    snap = Snapshot.of(bpy.types.Scene, {("frame_current",): 1})
    t0 = datetime.datetime(2026, 5, 1, 12, 0, tzinfo=datetime.UTC)

    def record(seconds: int, shade: float, frame: str) -> None:
        time = t0 + datetime.timedelta(seconds=seconds)
        rgba = numpy.full((4, 4, 4), (shade, shade, shade, 1.0), dtype=numpy.float32)
        height, width, channels = rgba.shape
        spec = OpenImageIO.ImageSpec(width, height, channels, OpenImageIO.FLOAT)
        spec.channelnames = tuple(f"ViewLayer.Combined.{channel}" for channel in "RGBA")
        spec.attribute("DateTime", time.strftime("%Y:%m:%d %H:%M:%S"))
        spec.attribute("Frame", frame)
        path = settled(emitted(tmp_path / f"{seconds}.exr", lambda _out: (Subimage(spec=spec, pixels=lambda: Ok(rgba)),)))
        rendered = settled(Multilayer.read(path))
        settled(history.recorded(active, snap, time, view, CompletedRender.stored(rendered, ocio_config, space=Some(linear))))

    record(0, 0.4, "1")
    (original,) = settled(history.held(active)).history.past
    record(5, 0.4, "1")
    (deduplicated,) = settled(history.held(active)).history.past
    assert deduplicated.value == original.value

    record(10, 0.8, "1")
    record(15, 0.8, "2")
    newest, changed_pixels, earliest = settled(history.held(active)).history.past
    assert earliest.value == original.value
    assert len({item.value for item in (newest, changed_pixels, earliest)}) == 3
    for entry, shade in ((newest, 0.8), (changed_pixels, 0.8), (earliest, 0.4)):
        image = settled(history.output(active, entry.value, ocio_config, Some("ViewLayer")))
        numpy.testing.assert_allclose(image.pixels, numpy.full((4, 4, 4), (shade, shade, shade, 1.0), dtype=numpy.float32), atol=1e-6)

    plain_img = bpy.data.images.new("PlainImage", width=2, height=2)
    assert settled(history.opened(active, plain_img, ocio_config)) == NOTHING
    refused(history.selected(active, bpy.context), Reason.ABSENT)


def test_charting_and_chart_calibration_recover_synthetic_matrix_and_clear_stale_samples(registered: Registered, scene: bpy.types.Scene, ocio_config: PyOpenColorIO.Config) -> None:
    """Recover a known color matrix and reject a mismatched target chart."""
    charting = Charting()
    editing = ChartEditing(horizontal="ARROW_LEFTRIGHT", vertical="ARROW_LEFTRIGHT")
    calibration = ChartCalibration(charts=editing)
    active = registered((charting, editing, calibration))
    linear = ocio_config.getColorSpace(PyOpenColorIO.ROLE_SCENE_LINEAR).getName()

    chart = PublishedChart.COLORCHECKER_CLASSIC
    placement = Charting.centered(chart, 1.5)
    ref_colors = settled(chart.values(ocio_config, linear))

    true_matrix = numpy.array([[1.15, -0.08, 0.02], [0.05, 0.92, -0.04], [-0.02, 0.06, 1.08]], dtype=numpy.float64)
    synth_src = tuple((float(r), float(g), float(b)) for r, g, b in numpy.asarray(ref_colors, dtype=numpy.float64) @ true_matrix.T)

    placed = PlacedChart(placement=placement, samples=synth_src, colorspace=linear)
    moved = placed.positioned(Charting.centered(chart, 2.0))
    assert not moved.samples

    src_img = bpy.data.images.new("ChartSrc", width=4, height=4)
    other_img = bpy.data.images.new("ChartOther", width=4, height=4)
    chart_att = settled(charting.charts.bound(active))
    settled(charting.placed.write(chart_att.struct(src_img), placed))
    settled(charting.placed.write(chart_att.struct(other_img), PlacedChart(placement=Charting.centered(PublishedChart.SPYDERCHECKR_24, 1.5), samples=synth_src[:24], colorspace=linear)))
    assert charting.sampled(active, scene, src_img)

    cal = settled(calibration.calibrations.read(active, scene))
    cal.source = src_img
    cal.target = Aim.REFERENCE.name
    cal.space = ocio_config.getColorSpace(PyOpenColorIO.ROLE_INTERCHANGE_SCENE).getName()
    cal.normalized = False
    cal.gain = True

    fitted = settled(calibration.calibrated(active, cal))
    numpy.testing.assert_allclose(fitted.calibration.matrix @ true_matrix, numpy.eye(3), atol=1e-3)

    cal.target = Aim.IMAGE.name
    cal.image = other_img
    outcome = calibration.calibrated(active, cal)
    assert isinstance(outcome, Error)
    fault, *extra = outcome.error
    assert not extra
    assert fault.reason.name == "MATCHED"
    assert fault.message == "Requires target on source chart COLORCHECKER_CLASSIC, got SPYDERCHECKR_24"


def test_hot_fingerprint_backlog_cancellation_and_tone_window_fallback(scene: bpy.types.Scene) -> None:
    """Invalidate one producer while another remains runnable during playback."""
    revisions = SceneRevisions()
    first = revisions.fingerprint(scene)
    revisions.advance(scene)
    second = revisions.fingerprint(scene)
    assert second.revision > first.revision

    backlog = PendingPreviews()

    main = PreviewJob(place="tile", key="draft", rank=PreviewPriority.SHOWN, run=lambda: Ok(None))
    peer = PreviewJob(place="tile", key="reference", rank=PreviewPriority.SHOWN, run=lambda: Ok(None), playback=True)

    def feed(_identity: Identity, _context: bpy.types.Context) -> Outcome[tuple[PreviewJob, ...]]:
        return Ok((main,))

    def comparison(_identity: Identity, _context: bpy.types.Context) -> Outcome[tuple[PreviewJob, ...]]:
        return Ok((peer,))

    backlog.merged(((feed, (main,)), (comparison, (peer,))))
    obsolete = (feed, backlog.generations[feed])
    current = (comparison, backlog.generations[comparison])
    assert [job for _, job in backlog.runnable(playing=True)] == [peer]

    backlog.bump_generation(feed)
    assert not backlog.is_current(obsolete)
    assert backlog.is_current(current)
    assert [job for _, job in backlog.runnable(playing=False)] == [peer]

    edited = PreviewJob(place=main.place, key="corrected", rank=main.rank, run=main.run)
    backlog.merged(((feed, (edited,)),))
    assert [job for _, job in backlog.runnable(playing=False)] == [edited, peer]

    assert compositing_log_window(PyOpenColorIO.Config.CreateRaw()) == DEFAULT_TONE_WINDOW == (-8.0, 6.0)
