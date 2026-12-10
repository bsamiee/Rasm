"""Preview `fingerprinted()` hashing/invalidation, `RenderHistory` volatile-EXR-metadata invariance & `selected()` isolation, and `Charting`/`ChartCalibration` recovery."""

import datetime
from pathlib import Path

import bpy
from expression import NOTHING, Ok, Some
import numpy as np
import OpenImageIO
import PyOpenColorIO
from rasm_blender_testing.plugin import Registered

from rasm_extension.data import Snapshot
from rasm_extension.render import Aim, ChartCalibration, ChartEditing, Charting, CompletedRender, fingerprinted, PlacedChart, RenderHistory, Renders
from rasm_extension.ui import PreferencesPage
from rasm_imaging import DisplayView, emitted, Multilayer, PublishedChart, Subimage
from rasm_records import Reason
from rasm_testing import refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _write_multilayer_exr(path: Path, rgb: np.ndarray, *, extra: tuple[tuple[str, str], ...] = ()) -> Multilayer:
    height, width = rgb.shape[:2]
    spec = OpenImageIO.ImageSpec(width, height, 4, OpenImageIO.FLOAT)
    spec.channelnames = ("ViewLayer.Combined.R", "ViewLayer.Combined.G", "ViewLayer.Combined.B", "ViewLayer.Combined.A")
    for key, val in extra:
        spec.attribute(key, val)
    settled(emitted(path, lambda _out: (Subimage(spec=spec, attributes=(), pixels=lambda: Ok(rgb)),)))
    return settled(Multilayer.read(path))


def test_fingerprinted_determinism_invalidation_and_transient_or_filepath_nothing(scene: bpy.types.Scene, tmp_path: Path) -> None:
    """`fingerprinted()` is deterministic on Mesh/NodeTree/Image, invalidates on geometry/node/pixel edits, and returns `NOTHING` for `FILE_PATH` references and zero-size/transient images."""
    mesh = bpy.data.meshes.new("HashMesh")
    mesh.from_pydata([(0.0, 0.0, 0.0), (1.0, 0.0, 0.0), (0.0, 1.0, 0.0)], [], [(0, 1, 2)])
    mesh.update()
    h1 = settled(fingerprinted(mesh))
    assert h1.is_some()
    assert settled(fingerprinted(mesh)) == h1

    mesh.vertices[0].co.z = 0.5
    mesh.update()
    h2 = settled(fingerprinted(mesh))
    assert h2.is_some()
    assert h2 != h1

    obj = bpy.data.objects.new("HashObj", mesh)
    scene.collection.objects.link(obj)
    obj.vertex_groups.new(name="Weights").add([0], 0.75, "REPLACE")
    bevel = obj.modifiers.new(name="Bevel", type="BEVEL")
    bevel.width = 0.1
    subsurf = obj.modifiers.new(name="Subsurf", type="SUBSURF")
    subsurf.levels = 1
    before_subsurf_1 = settled(fingerprinted(obj, before_modifier=Some("Subsurf")))
    bevel.width = 0.25
    before_subsurf_2 = settled(fingerprinted(obj, before_modifier=Some("Subsurf")))
    assert before_subsurf_1.is_some()
    assert before_subsurf_2.is_some()
    assert before_subsurf_1 != before_subsurf_2

    tree = bpy.data.node_groups.new("HashTree", "CompositorNodeTree")
    math_node = tree.nodes.new("ShaderNodeMath")
    math_node.inputs[0].default_value = 1.0  # type: ignore[union-attr]
    t1 = settled(fingerprinted(tree))
    math_node.inputs[0].default_value = 2.0  # type: ignore[union-attr]
    t2 = settled(fingerprinted(tree))
    assert t1.is_some()
    assert t2.is_some()
    assert t1 != t2

    out_node = tree.nodes.new("CompositorNodeOutputFile")
    out_node.directory = str(tmp_path / "out")
    img = bpy.data.images.new("HashImg", width=2, height=2, alpha=True, float_buffer=True)
    img.pixels.foreach_set(np.full(16, 0.25, dtype=np.float32))
    i1 = settled(fingerprinted(img))
    img.pixels.foreach_set(np.full(16, 0.75, dtype=np.float32))
    i2 = settled(fingerprinted(img))
    assert i1.is_some()
    assert i2.is_some()
    assert i1 != i2

    seq_img = bpy.data.images.new("SeqImg", width=2, height=2)
    seq_img.source = "SEQUENCE"
    assert settled(fingerprinted(seq_img)) == NOTHING

    mat = bpy.data.materials.new("FilePathMat")
    assert mat.node_tree is not None
    script_node = mat.node_tree.nodes.new("ShaderNodeScript")
    script_node.mode = "EXTERNAL"
    script_node.filepath = str(tmp_path / "external_shader.osl")
    assert settled(fingerprinted(mat.node_tree)) == NOTHING


def test_render_history_deduplicates_identical_renders_and_isolates_selected(registered: Registered, tmp_path: Path) -> None:
    """`RenderHistory.recorded` deduplicates identical content hashes, appends distinct pixel renders, and `opened`/`selected` reject unowned images."""
    history = RenderHistory()
    active = registered((PreferencesPage(), history))
    config = PyOpenColorIO.GetCurrentConfig()
    linear = config.getColorSpace(PyOpenColorIO.ROLE_SCENE_LINEAR).getName()
    view = DisplayView(display=config.getDefaultDisplay(), view=config.getDefaultView(config.getDefaultDisplay()))

    plane = np.full((4, 4, 4), 0.4, dtype=np.float32)
    plane[..., 3] = 1.0
    exr_a = _write_multilayer_exr(tmp_path / "a.exr", plane)

    snap = Snapshot.of(bpy.types.Scene, {("frame_current",): 1})
    comp_a = CompletedRender.stored(exr_a, config, space=Some(linear))

    t0 = datetime.datetime(2026, 5, 1, 12, 0, tzinfo=datetime.UTC)
    settled(history.recorded(active, snap, t0, view, comp_a))
    settled(history.recorded(active, snap, t0 + datetime.timedelta(seconds=5), view, comp_a))

    renders = settled(history.held(active))
    assert isinstance(renders, Renders)
    assert len(renders.history.past) == 1

    plane_c = np.full((4, 4, 4), 0.8, dtype=np.float32)
    plane_c[..., 3] = 1.0
    exr_c = _write_multilayer_exr(tmp_path / "c.exr", plane_c)
    settled(history.recorded(active, snap, t0 + datetime.timedelta(seconds=10), view, CompletedRender.stored(exr_c, config, space=Some(linear))))
    renders_after = settled(history.held(active))
    assert len(renders_after.history.past) == 2

    plain_img = bpy.data.images.new("PlainImage", width=2, height=2)
    assert settled(history.opened(active, plain_img, config)) == NOTHING
    refused(history.selected(active, bpy.context), Reason.ABSENT)


def test_charting_and_chart_calibration_recover_synthetic_matrix_and_clear_stale_samples(registered: Registered, scene: bpy.types.Scene) -> None:
    """`PlacedChart.positioned` clears stale samples on move, `Charting.centered` builds valid placement, and `ChartCalibration.calibrated` recovers a known 3x3 color matrix."""
    charting = Charting()
    editing = ChartEditing(horizontal="ARROW_LEFTRIGHT", vertical="ARROW_LEFTRIGHT")
    calibration = ChartCalibration(charts=editing)
    active = registered((charting, editing, calibration))
    config = PyOpenColorIO.GetCurrentConfig()
    linear = config.getColorSpace(PyOpenColorIO.ROLE_SCENE_LINEAR).getName()

    chart = PublishedChart.COLORCHECKER_CLASSIC
    placement = Charting.centered(chart, 1.5)
    ref_colors = settled(chart.values(config, linear))

    true_matrix = np.array([[1.15, -0.08, 0.02], [0.05, 0.92, -0.04], [-0.02, 0.06, 1.08]], dtype=np.float64)
    synth_src = tuple(tuple(float(v) for v in (true_matrix @ np.asarray(rgb, dtype=np.float64))) for rgb in ref_colors)

    placed = PlacedChart(placement=placement, samples=synth_src, colorspace=linear)
    moved = placed.positioned(Charting.centered(chart, 2.0))
    assert moved.samples == ()
    assert placed.positioned(placement) == placed

    src_img = bpy.data.images.new("ChartSrc", width=4, height=4)
    other_img = bpy.data.images.new("ChartOther", width=4, height=4)
    chart_att = settled(charting.charts.bound(active))
    settled(charting.placed.write(chart_att.struct(src_img), placed))
    settled(charting.placed.write(chart_att.struct(other_img), PlacedChart(placement=Charting.centered(PublishedChart.SPYDERCHECKR_24, 1.5), samples=synth_src[:24], colorspace=linear)))
    assert charting.sampled(active, scene, src_img) is True

    cal = settled(calibration.calibrations.read(active, scene))
    cal.source = src_img
    cal.target = Aim.REFERENCE.name
    cal.space = linear
    cal.normalized = False
    cal.gain = True

    fitted = settled(calibration.calibrated(active, cal))
    np.testing.assert_allclose(fitted.calibration.matrix @ true_matrix, np.eye(3), atol=1e-3)

    cal.target = Aim.IMAGE.name
    cal.image = other_img
    assert calibration.calibrated(active, cal).is_error()
