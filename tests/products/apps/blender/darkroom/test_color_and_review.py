"""Darkroom color tools (`stock`, `looks`, lifted `luts` and `ToneResponse`), interface readouts, and review tools (`proof`, `calibration`, `metering`, `results`)."""

from pathlib import Path
from types import SimpleNamespace

import bpy
from expression import NOTHING, Ok, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import pytest

from rasm.blender_host.bench.devices import configure_cycles_cpu
from rasm.blender_host.pixels import assert_pixels_close
from rasm.blender_host.plugin import CallOp
from rasm.blender_host.sampling import PreviewSampler
from rasm.testing.arrays import uniform_rgba
from rasm.testing.outcomes import raised, refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [LOOKS_AND_STOCK]


def test_looks_film_views_produce_monotonic_bounded_ocio_transforms_with_stock_character(
    darkroom: SimpleNamespace, call_op: CallOp, ocio_config: PyOpenColorIO.Config, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Installed film views and runtime `apply_film_stock` preserve the gray ramp and each stock's color character."""
    install = darkroom.looks.film_install
    monkeypatch.setenv("BLENDER_USER_DATAFILES", str(tmp_path))
    folder = install.folder.resolve()
    assert folder.parent == tmp_path.resolve(), folder
    assert settled(call_op(darkroom.identity, install.installing.key)) == {"FINISHED"}

    config = PyOpenColorIO.Config.CreateFromFile(str(folder / "config.ocio"))
    names = ("Film", "Film Nostalgia", "Film Silver")
    assert set(config.getViewTransformNames()) - set(ocio_config.getViewTransformNames()) == set(names)

    space = settled(darkroom.module("rasm.imaging.color.film").Film.space.space_name(config))
    to_scene = PyOpenColorIO.ColorSpaceTransform(src=space, dst=PyOpenColorIO.ROLE_INTERCHANGE_SCENE)
    from_display = PyOpenColorIO.ColorSpaceTransform(src=space, dst=PyOpenColorIO.ROLE_INTERCHANGE_DISPLAY, direction=PyOpenColorIO.TRANSFORM_DIR_INVERSE)
    ramp = numpy.repeat(numpy.array([0.0, 0.02, 0.18, 1.0, 4.0, 16.0], dtype=numpy.float32)[:, None], 3, axis=-1)
    evaluated: dict[str, NDArray[numpy.float32]] = {
        name: settled(
            darkroom.processors.converted(
                config, PyOpenColorIO.GroupTransform([to_scene, config.getViewTransform(name).getTransform(PyOpenColorIO.VIEWTRANSFORM_DIR_FROM_REFERENCE), from_display]), ramp
            )
        )
        for name in names
    }
    samples = numpy.stack(tuple(evaluated.values()))
    assert numpy.isfinite(samples).all()
    assert samples.min() >= -1e-4
    assert samples.max() <= 1.0 + 1e-4
    assert (numpy.diff(samples.mean(axis=-1), axis=-1) >= -1e-4).all()

    mid_default = evaluated["Film"][2]
    mid_nostalgia = evaluated["Film Nostalgia"][2]
    mid_silver = evaluated["Film Silver"][2]
    assert float(mid_nostalgia[0] - mid_nostalgia[2]) > float(mid_default[0] - mid_default[2])
    assert float(mid_silver.mean()) < float(mid_default.mean())


def test_stock_curated_looks_proof_stepping_and_runtime_film_stock(darkroom: SimpleNamespace, camera_scene: bpy.types.Scene, call_op: CallOp) -> None:
    """Curated 12-look catalog omits Rhino Filmic, authors distinct Cyanotype/Newsprint/Dusk/Film 500T recipes, `apply_film_stock` works without restart, and `Stepped` enforces domain bounds."""
    expected = ("Daylight", "Overcast", "Dusk", "Night", "Film 500T", "Monochrome", "Cyanotype", "Newsprint", "High Key", "Archival Print", "Warm Plaster", "Cool Steel")
    assert tuple(darkroom.stock.looks) == expected
    assert all("Rhino Filmic" not in name for name in darkroom.stock.looks)

    edges_cls = darkroom.module("effects.finish.edges").Edges
    pattern_cls = darkroom.module("effects.finish.patterns").Pattern
    vignette_cls = darkroom.module("effects.optics.lens").Vignette
    film_cls = darkroom.module("effects.formation.tone").FilmTone
    halation_cls = darkroom.module("effects.optics.glare").Halation

    def record_types(look_name: str) -> tuple[type, ...]:
        return tuple(type(entry.record) for layer in darkroom.stock.looks[look_name].structure.layers for entry in layer.effects)

    assert edges_cls in record_types("Cyanotype")
    assert pattern_cls in record_types("Newsprint")
    assert vignette_cls in record_types("Dusk")
    assert {film_cls, halation_cls} <= set(record_types("Film 500T"))

    assert settled(call_op(darkroom.identity, darkroom.looks.apply_film_stock.key, {"stock": "Film Silver"})) == {"FINISHED"}
    film = darkroom.module("effects.formation.tone").film
    film_entries = tuple(film.entries(darkroom.identity, camera_scene))
    assert len(film_entries) == 1
    values = darkroom.inputs.valued(settled(darkroom.inputs.captured(darkroom.identity, film_entries[0])))
    assert values["stock"] == "Film Silver"

    exposure = darkroom.module("effects.grade.exposure")
    entry = darkroom.place(camera_scene, exposure.exposure, values={exposure.STOPS.key: 0.5})
    camera_scene.compositor_effects.active = entry
    stepped = settled(darkroom.proof.stepped(darkroom.identity, camera_scene))
    strip = settled(darkroom.proof.STRIP.bound(darkroom.identity)).struct(camera_scene)
    low, high = stepped.domain
    assert stepped.candidates(strip.count, strip.spread)[strip.count // 2] == pytest.approx(0.5)
    spread = 2 * (high - low) / stepped.span(1.0)
    assert not stepped.within_domain(spread)
    clamped = stepped.candidates(strip.count, spread)
    assert (clamped[0], clamped[-1]) == pytest.approx((low, high))


# --- [LUTS]


def test_luts_selected_filters_pointwise_plain_blend_and_closing_respects_formation(darkroom: SimpleNamespace, camera_scene: bpy.types.Scene, sampler: PreviewSampler) -> None:
    """`selected` keeps render-enabled plain-blend pointwise entries, reports `OUTSIDE` faults for non-pointwise/mixed entries, and `closing` omits scene view when `Formation` is present."""
    exposure_mod = darkroom.module("effects.grade.exposure")
    display_mod = darkroom.module("effects.formation.display")
    tone_mod = darkroom.module("effects.formation.tone")
    masks = darkroom.module("rasm.blender.render.compositor.masks")

    exp_entry = darkroom.place(camera_scene, exposure_mod.exposure, values={exposure_mod.STOPS.key: 1.0})
    disabled_exp = darkroom.place(camera_scene, exposure_mod.exposure, values={exposure_mod.STOPS.key: 2.0})
    disabled_exp.enable_for_render = False

    mixed_exp = darkroom.place(camera_scene, exposure_mod.exposure, values={darkroom.inputs.path_key(masks.BLEND, masks.OPACITY): 0.5})
    spatial_entry = darkroom.place(camera_scene, exposure_mod.local_exposure)
    neutral_entry = darkroom.place(camera_scene, tone_mod.neutral)

    kept, faults = darkroom.luts.selected(darkroom.chain.rows, darkroom.identity, camera_scene, NOTHING)
    assert kept == (exp_entry, neutral_entry)
    assert all(fault.reason is darkroom.faults.Reason.OUTSIDE for fault in faults)
    assert {fault.subject for fault in faults} == {mixed_exp.name, spatial_entry.name}

    tone_only, tone_faults = darkroom.luts.selected(darkroom.chain.rows, darkroom.identity, camera_scene, Some(frozenset({tone_mod.neutral.kind})))
    assert tone_only == (neutral_entry,)
    assert tone_faults == ()

    without_formation = darkroom.luts.closing(darkroom.chain.rows, darkroom.identity, camera_scene, (exp_entry, neutral_entry), formation_kind=display_mod.formation.kind)
    assert without_formation == Some(darkroom.spaces.viewed(camera_scene))

    formation_entry = darkroom.place(camera_scene, display_mod.formation)
    with_formation = darkroom.luts.closing(darkroom.chain.rows, darkroom.identity, camera_scene, (exp_entry, formation_entry), formation_kind=display_mod.formation.kind)
    assert with_formation == NOTHING

    lattice = darkroom.color_luts.Lattice(size=5)
    samples = settled(lattice.samples())
    baked = sampler((exp_entry,), samples)
    assert_pixels_close(baked, samples * 2.0, rtol=1e-4, atol=1e-5, label="lut-sample-exposure")
    refused(darkroom.chain.rows.offering("nonexistent_effect"), darkroom.faults.Reason.ABSENT)


# --- [RESPONSE]


@pytest.mark.usefixtures("sampler")
def test_tone_response_derives_log_window_renders_curve_and_handles_raw_config(darkroom: SimpleNamespace, camera_scene: bpy.types.Scene, monkeypatch: pytest.MonkeyPatch) -> None:
    """`ToneResponse` charts placed tone entries through its public `chart`/`fed`/`Job` flow across the compositing log window and falls back to `DEFAULT_TONE_WINDOW` on raw configs."""
    tone_mod = darkroom.module("effects.formation.tone")
    handlers_mod = darkroom.module("rasm.blender.ui.drawing.handlers")
    theme_mod = darkroom.module("rasm.blender.ui.resources.theme")
    areas_mod = darkroom.module("rasm.blender.ui.screens.areas")
    neutral_entry = darkroom.place(camera_scene, tone_mod.neutral)

    signal = handlers_mod.Signal()
    metrics = theme_mod.Metrics.read()
    response_row = darkroom.looks.tone_response
    attachment = response_row.attachment

    manager = bpy.context.window_manager
    assert manager is not None
    assert manager.windows
    window = manager.windows[0]
    editors = areas_mod.AreaQuery(space=type(window.screen.areas[0].spaces[0]))
    settled(attachment.read(darkroom.identity, window.screen)).shown = True

    assert settled(response_row.chart(darkroom.identity, metrics)) == NOTHING
    jobs = settled(response_row.fed(signal, editors, darkroom.identity, bpy.context))
    assert len(jobs) == 1
    settled(jobs[0].run())

    shown = settled(response_row.chart(darkroom.identity, metrics))
    chart = shown.value
    assert chart.caption == ("Tone Response",)
    assert len(chart.labels) == len(response_row.levels)

    label_ys = numpy.array([label.y for label in chart.labels], dtype=numpy.float32)
    assert numpy.all(numpy.diff(label_ys) > 0.0)
    assert settled(response_row.fed(signal, editors, darkroom.identity, bpy.context)) == ()

    assert darkroom.scopes.compositing_log_window(PyOpenColorIO.Config.CreateRaw()) == darkroom.scopes.DEFAULT_TONE_WINDOW
    monkeypatch.setattr(PyOpenColorIO, "GetCurrentConfig", PyOpenColorIO.Config.CreateRaw)
    refused(response_row.fed(signal, editors, darkroom.identity, bpy.context), darkroom.module("rasm.imaging.errors").ImagingReason.INVALID_SPACE)

    monkeypatch.undo()
    settled(darkroom.chain.rows.removed(darkroom.identity, camera_scene, neutral_entry.name))
    assert settled(response_row.fed(signal, editors, darkroom.identity, bpy.context)) == ()


# --- [CALIBRATION]


def test_chart_calibration_recovers_known_color_matrix_and_restores_primaries_through_compositor(
    darkroom: SimpleNamespace, camera_scene: bpy.types.Scene, sampler: PreviewSampler, ocio_config: PyOpenColorIO.Config
) -> None:
    """Fitting a ColorChecker transformed by a known 3x3 matrix recovers its exact inverse, and writing it into `Primaries` restores reference patches in the compositor."""
    colorimetry_mod = darkroom.module("effects.grade.colorimetry")
    chart = darkroom.calibration.PublishedChart.COLORCHECKER_CLASSIC
    reference = numpy.asarray(settled(chart.values(ocio_config)), dtype=numpy.float64)

    skew = numpy.array([[0.85, 0.12, 0.03], [0.05, 0.90, 0.05], [0.04, 0.08, 0.88]], dtype=numpy.float64)
    measured = (reference @ skew.T).astype(numpy.float64)
    pairs = tuple((tuple(map(float, m)), tuple(map(float, r))) for m, r in zip(measured, reference))
    fit = settled(darkroom.calibration.Calibration.fit(pairs))
    recovered = numpy.asarray(fit.color_matrix, dtype=numpy.float64)
    numpy.testing.assert_allclose(recovered @ skew, numpy.eye(3), atol=1e-4)

    entry = darkroom.place(
        camera_scene,
        colorimetry_mod.primaries,
        values={
            darkroom.inputs.path_key(colorimetry_mod.REMAP): colorimetry_mod.MIXER.item.name,
            **{darkroom.inputs.path_key(socket): tuple(map(float, row)) for socket, row in zip(colorimetry_mod.MIXER.inputs, fit.color_matrix)},
        },
    )
    patch_plane = numpy.concatenate((measured.reshape(4, 6, 3), numpy.ones((4, 6, 1))), axis=-1).astype(numpy.float32)
    corrected = sampler((entry,), patch_plane)
    assert_pixels_close(corrected[..., :3], reference.reshape(4, 6, 3).astype(numpy.float32), rtol=0.0, atol=2e-3, label="calibration-primaries")


# --- [METERING]


def test_auto_exposure_meters_exact_stops_enforces_dead_band_and_refuses_missing_exposure(darkroom: SimpleNamespace, camera_scene: bpy.types.Scene, call_op: CallOp) -> None:
    """`AutoExposure.consumed` recovers exact `-log2(L / GRAY) + bias` stops; `stepped` respects dead band & speed; `meter_exposure` refuses `ABSENT` with no `Exposure` entry."""
    exposure_mod = darkroom.module("effects.grade.exposure")
    tone_mod = darkroom.module("effects.formation.tone")
    auto_exposure = darkroom.metering.AutoExposure

    with pytest.raises(RuntimeError, match="exposure"):
        raised(call_op(darkroom.identity, darkroom.metering.meter_exposure.key))

    exp_entry = darkroom.place(camera_scene, exposure_mod.exposure, values={exposure_mod.STOPS.key: 0.0})
    neutral_entry = darkroom.place(camera_scene, tone_mod.neutral)
    spatial_entry = darkroom.place(camera_scene, exposure_mod.local_exposure)

    assert auto_exposure.viewport_entries(darkroom.identity, camera_scene) == (neutral_entry,)
    assert spatial_entry not in auto_exposure.viewport_entries(darkroom.identity, camera_scene)

    settings = settled(auto_exposure.attachment.read(darkroom.identity, camera_scene))
    settings.bias = 0.5
    settings.use_region = False

    gray = darkroom.processors.GRAY
    level = float(gray * (2.0 ** (-1.75)))
    plane = uniform_rgba((level, level, level), shape=(8, 8))
    image_file = darkroom.images.ImageFile(pixels=plane, colorspace=PyOpenColorIO.ROLE_SCENE_LINEAR)
    settled(auto_exposure.consumed(darkroom.identity, camera_scene, exp_entry, image_file))
    measured_stops = settled(exposure_mod.gain(darkroom.identity, camera_scene))
    assert measured_stops == pytest.approx(2.25, abs=1e-4)

    settings.use_follow = True
    settings.follow.band = 0.2
    settings.follow.speed = 0.5
    handle = darkroom.data.Handle.of(camera_scene)
    readings = darkroom.metering.READINGS[darkroom.identity]

    inside_token = object()
    readings[handle] = (inside_token, 2.35)
    settled(auto_exposure.stepped(darkroom.identity, handle, inside_token))
    assert settled(exposure_mod.gain(darkroom.identity, camera_scene, enabled=darkroom.entries.Enabled.PREVIEW)) == pytest.approx(2.25, abs=1e-4)

    outside_token = object()
    readings[handle] = (outside_token, 3.25)
    settled(auto_exposure.stepped(darkroom.identity, handle, outside_token))
    assert settled(exposure_mod.gain(darkroom.identity, camera_scene, enabled=darkroom.entries.Enabled.PREVIEW)) == pytest.approx(2.75, abs=1e-4)

    readings.clear()


# --- [RESULTS]


def test_frame_charts_capture_and_history_view_includes_scene_exposure_gain(darkroom: SimpleNamespace, camera_scene: bpy.types.Scene, tmp_path: Path, ocio_config: PyOpenColorIO.Config) -> None:
    """Frame charts track a captured render slot and its clipping. History view incorporates scene exposure."""
    exposure_mod = darkroom.module("effects.grade.exposure")
    charts = next(row for row in darkroom.results.rows if isinstance(row, darkroom.results.FrameCharts))
    manager = bpy.context.window_manager
    assert manager is not None
    window = manager.windows[0]
    area = max(window.screen.areas, key=lambda entry: entry.width * entry.height)
    area.type = "IMAGE_EDITOR"
    editor = area.spaces.active
    assert isinstance(editor, bpy.types.SpaceImageEditor)
    configure_cycles_cpu(camera_scene, resolution=(8, 8))
    with bpy.context.temp_override(window=window, area=area, scene=camera_scene):
        assert bpy.ops.render.render() == {"FINISHED"}
    editor.image = camera_scene.render_image
    slot = darkroom.results.shown_slot(camera_scene, editor)
    assert slot is not None

    def framed() -> object:
        with bpy.context.temp_override(window=window, area=area, scene=camera_scene):
            captured: object = settled(charts.read(darkroom.identity, lambda _: True, lambda _switches, frame: Ok(Some(frame.source.pixels))))
            return captured

    assert framed() == NOTHING

    linear = ocio_config.getColorSpace(PyOpenColorIO.ROLE_SCENE_LINEAR).getName()
    plane = uniform_rgba((0.25, 0.25, 0.25))
    exr_path = tmp_path / "captured.exr"
    settled(darkroom.images.ImageFile(pixels=plane, colorspace=linear).written(exr_path, darkroom.formats.Storage(), {}, ocio_config))
    multilayer = settled(darkroom.module("rasm.imaging.files.multilayer").Multilayer.read(exr_path))
    frames = darkroom.module("rasm.blender.render.outputs.frames")
    stored = frames.CompletedRender.stored(multilayer, ocio_config, space=Some(linear), raw=Some(frames.RenderSource(space=linear)))
    completed = msgspec.structs.replace(stored, slot_name=slot[1])
    consumer = settled(charts.captured(darkroom.identity, camera_scene, ocio_config))
    settled(consumer(completed))

    capture = framed()
    assert isinstance(capture, Some)
    assert isinstance(capture.value, numpy.ndarray)
    assert capture.value.dtype == numpy.dtype(numpy.float32)
    assert_pixels_close(numpy.asarray(capture.value, dtype=numpy.float32), plane, rtol=0.0, atol=0.0, label="captured-frame")
    with bpy.context.temp_override(window=window, area=area, scene=camera_scene):
        clipping = darkroom.results.clipping(darkroom.identity, bpy.context)
        assert isinstance(clipping, Some)
        assert clipping.value.high_union_count == clipping.value.low_union_count == 0

    base_view = settled(darkroom.results.history.view(darkroom.identity, camera_scene))
    darkroom.place(camera_scene, exposure_mod.exposure, values={exposure_mod.STOPS.key: 1.5})
    boosted_view = settled(darkroom.results.history.view(darkroom.identity, camera_scene))
    assert boosted_view.exposure == pytest.approx(base_view.exposure + 1.5, abs=1e-5)
