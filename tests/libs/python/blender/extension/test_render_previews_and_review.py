"""Preview `fingerprinted()` hashing/invalidation, `RenderHistory` volatile-EXR-metadata invariance & `selected()` isolation, and `Charting`/`ChartCalibration` recovery."""

import datetime
from pathlib import Path

import bpy
from expression import Error, NOTHING, Ok, Some
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.data.rna.snapshots import Snapshot
from rasm.blender.render.compositor.effects import EffectScale
from rasm.blender.render.outputs.results import CompletedRender
from rasm.blender.render.previews.fingerprints import bump_depsgraph_revision, fingerprinted, hot_fingerprint
from rasm.blender.render.previews.queue import Backlog, Job, Rank
from rasm.blender.render.previews.tiles import EffectPreview, TileCache, TileKey
from rasm.blender.render.review.calibration import Aim, ChartCalibration
from rasm.blender.render.review.history import RenderHistory
from rasm.blender.render.review.scopes import Charting, compositing_log_window, DEFAULT_TONE_WINDOW, PlacedChart
from rasm.blender.render.review.viewer import ChartEditing
from rasm.blender.ui.elements.panels import PreferencesPage
from rasm.blender_host.plugin import Registered
from rasm.imaging.color.calibration import PublishedChart
from rasm.imaging.color.processors import DisplayView
from rasm.imaging.files.images import emitted, Subimage
from rasm.imaging.files.multilayer import Multilayer
from rasm.imaging.geometry.frames import Raster, Region
from rasm.records import Outcome, Reason
from rasm.testing import refused, settled
from rasm.testing.arrays import uniform_rgba

# --- [OPERATIONS] -----------------------------------------------------------------------


def _write_multilayer_exr(path: Path, rgb: NDArray[numpy.float32]) -> Multilayer:
    height, width = rgb.shape[:2]
    spec = OpenImageIO.ImageSpec(width, height, 4, OpenImageIO.FLOAT)
    spec.channelnames = ("ViewLayer.Combined.R", "ViewLayer.Combined.G", "ViewLayer.Combined.B", "ViewLayer.Combined.A")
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
    assert isinstance(bevel, bpy.types.BevelModifier)
    bevel.width = 0.1
    subsurf = obj.modifiers.new(name="Subsurf", type="SUBSURF")
    assert isinstance(subsurf, bpy.types.SubsurfModifier)
    subsurf.levels = 1
    before_subsurf_1 = settled(fingerprinted(obj, before_modifier=Some("Subsurf")))
    bevel.width = 0.25
    before_subsurf_2 = settled(fingerprinted(obj, before_modifier=Some("Subsurf")))
    assert before_subsurf_1.is_some()
    assert before_subsurf_2.is_some()
    assert before_subsurf_1 != before_subsurf_2

    tree = bpy.data.node_groups.new("HashTree", "CompositorNodeTree")
    assert tree is not None
    math_node = tree.nodes.new("ShaderNodeMath")
    val_in = math_node.inputs[0]
    assert isinstance(val_in, bpy.types.NodeSocketFloat)
    val_in.default_value = 1.0
    t1 = settled(fingerprinted(tree))
    val_in.default_value = 2.0
    t2 = settled(fingerprinted(tree))
    assert t1.is_some()
    assert t2.is_some()
    assert t1 != t2

    img = bpy.data.images.new("HashImg", width=2, height=2, alpha=True, float_buffer=True)
    img.pixels.foreach_set(numpy.full(16, 0.25, dtype=numpy.float32))
    i1 = settled(fingerprinted(img))
    img.pixels.foreach_set(numpy.full(16, 0.75, dtype=numpy.float32))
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
    assert isinstance(script_node, bpy.types.ShaderNodeScript)
    script_node.mode = "EXTERNAL"
    script_node.filepath = str(tmp_path / "external_shader.osl")
    assert settled(fingerprinted(mat.node_tree)) == NOTHING


def test_render_history_deduplicates_identical_renders_and_isolates_selected(registered: Registered, tmp_path: Path, ocio_config: PyOpenColorIO.Config) -> None:
    """`RenderHistory.recorded` deduplicates identical content hashes, appends distinct pixel renders, and `opened`/`selected` reject unowned images."""
    history = RenderHistory()
    active = registered((PreferencesPage(), history))
    linear = ocio_config.getColorSpace(PyOpenColorIO.ROLE_SCENE_LINEAR).getName()
    view = DisplayView(display=ocio_config.getDefaultDisplay(), view=ocio_config.getDefaultView(ocio_config.getDefaultDisplay()))

    plane = uniform_rgba((0.4, 0.4, 0.4))
    exr_a = _write_multilayer_exr(tmp_path / "a.exr", plane)

    snap = Snapshot.of(bpy.types.Scene, {("frame_current",): 1})
    comp_a = CompletedRender.stored(exr_a, ocio_config, space=Some(linear))

    t0 = datetime.datetime(2026, 5, 1, 12, 0, tzinfo=datetime.UTC)
    settled(history.recorded(active, snap, t0, view, comp_a))
    settled(history.recorded(active, snap, t0 + datetime.timedelta(seconds=5), view, comp_a))

    renders = settled(history.held(active))
    assert len(renders.history.past) == 1

    plane_c = uniform_rgba((0.8, 0.8, 0.8))
    exr_c = _write_multilayer_exr(tmp_path / "c.exr", plane_c)
    settled(history.recorded(active, snap, t0 + datetime.timedelta(seconds=10), view, CompletedRender.stored(exr_c, ocio_config, space=Some(linear))))
    renders_after = settled(history.held(active))
    assert len(renders_after.history.past) == 2

    plain_img = bpy.data.images.new("PlainImage", width=2, height=2)
    assert settled(history.opened(active, plain_img, ocio_config)) == NOTHING
    refused(history.selected(active, bpy.context), Reason.ABSENT)


def test_charting_and_chart_calibration_recover_synthetic_matrix_and_clear_stale_samples(registered: Registered, scene: bpy.types.Scene, ocio_config: PyOpenColorIO.Config) -> None:
    """`PlacedChart.positioned` clears stale samples on move, `Charting.centered` builds valid placement, and `ChartCalibration.calibrated` recovers a known 3x3 color matrix."""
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
    cal.space = linear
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


def test_hot_fingerprint_tile_cache_lru_backlog_cancellation_and_tone_window_fallback(scene: bpy.types.Scene) -> None:
    """L1 `hot_fingerprint` bumps cleanly, `TileCache` enforces LRU & `EffectScale.FINE`, `Backlog` drops stale generations, and `compositing_log_window` falls back to `[-8, +6]`."""
    first = hot_fingerprint(scene)
    bump_depsgraph_revision(scene)
    second = hot_fingerprint(scene)
    assert second.revision > first.revision
    assert first != second

    cache = TileCache(capacity=2)
    raster = Raster(bounds=Region(), shape=(4, 4))
    dummy = EffectPreview(key="tile", pixels=uniform_rgba((0.2, 0.3, 0.4)), data=raster, camera=raster)
    k1 = TileKey(l1_revision=1, effect_digest=b"a", side=64, working_space="Linear", scale=EffectScale.BROAD)
    k2 = TileKey(l1_revision=1, effect_digest=b"b", side=64, working_space="Linear", scale=EffectScale.FINE)
    k3 = TileKey(l1_revision=2, effect_digest=b"c", side=64, working_space="Linear", scale=EffectScale.BROAD)
    cache.put(k1, dummy)
    cache.put(k2, dummy)
    assert cache.get(k1) == Some(dummy)
    cache.put(k3, dummy)
    assert cache.get(k2) == NOTHING
    assert cache.get(k1) == Some(dummy)
    assert cache.get(k3) == Some(dummy)

    backlog = Backlog()

    def feed(_identity: Identity, _context: bpy.types.Context) -> Outcome[tuple[Job, ...]]:
        return Ok(())

    feed_id = backlog.register_feed(feed)
    backlog.merged(((feed, (Job(place="tile", key="v1", rank=Rank.SHOWN, run=lambda: Ok(None)),)),))
    gen1 = backlog.generations[feed_id]
    assert backlog.is_current((feed_id, gen1))
    backlog.bump_generation(feed)
    assert backlog.generations[feed_id] > gen1
    assert not backlog.is_current((feed_id, gen1))

    assert compositing_log_window(PyOpenColorIO.Config.CreateRaw()) == DEFAULT_TONE_WINDOW == (-8.0, 6.0)
