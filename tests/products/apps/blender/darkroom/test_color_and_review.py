"""Darkroom color tools (`stock`, `looks`, lifted `luts` and `ToneResponse`), interface readouts, and review tools (`proof`, `calibration`, `metering`, `results`)."""

from pathlib import Path

import bpy
from expression import NOTHING, Ok, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import pytest

from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.render.compositor.catalog import OfferedEffects
from rasm.blender_host.bench.devices import configure_cycles_cpu
from rasm.blender_host.pixels import assert_pixels_close
from rasm.blender_host.plugin import CallOp, Installed
from rasm.blender_host.sampling import EffectPlacement, PreviewSampler
from rasm.testing.arrays import uniform_rgba
from rasm.testing.outcomes import raised, refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [LOOKS_AND_STOCK]


def test_looks_film_views_produce_monotonic_bounded_ocio_transforms_with_stock_character(
    installed: Installed, identity: Identity, call_op: CallOp, ocio_config: PyOpenColorIO.Config, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Installed film views and runtime `apply_film_stock` preserve the gray ramp and each stock's color character."""
    install = installed("color.looks").film_install
    monkeypatch.setenv("BLENDER_USER_DATAFILES", str(tmp_path))
    folder = install.folder.resolve()
    assert folder.parent == tmp_path.resolve(), folder
    assert settled(call_op(identity, install.installing.key)) == {"FINISHED"}

    config = PyOpenColorIO.Config.CreateFromFile(str(folder / "config.ocio"))
    names = ("Film", "Film Nostalgia", "Film Silver")
    assert set(config.getViewTransformNames()) - set(ocio_config.getViewTransformNames()) == set(names)

    space = settled(installed("rasm.imaging.color.film").Film.space.space_name(config))
    to_scene = PyOpenColorIO.ColorSpaceTransform(src=space, dst=PyOpenColorIO.ROLE_INTERCHANGE_SCENE)
    from_display = PyOpenColorIO.ColorSpaceTransform(src=space, dst=PyOpenColorIO.ROLE_INTERCHANGE_DISPLAY, direction=PyOpenColorIO.TRANSFORM_DIR_INVERSE)
    ramp = numpy.repeat(numpy.array([0.0, 0.02, 0.18, 1.0, 4.0, 16.0], dtype=numpy.float32)[:, None], 3, axis=-1)
    evaluated: dict[str, NDArray[numpy.float32]] = {
        name: settled(
            installed("rasm.imaging.color.processors").converted(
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


def test_stock_curated_looks_proof_stepping_and_runtime_film_stock(installed: Installed, identity: Identity, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, call_op: CallOp) -> None:
    """Curated 12-look catalog omits Rhino Filmic, authors distinct Cyanotype/Newsprint/Dusk/Film 500T recipes, `apply_film_stock` works without restart, and `Stepped` enforces domain bounds."""
    inputs = installed("rasm.blender.render.compositor.inputs")
    proof = installed("review.proof")
    stock = installed("color.stock")

    expected = ("Daylight", "Overcast", "Dusk", "Night", "Film 500T", "Monochrome", "Cyanotype", "Newsprint", "High Key", "Archival Print", "Warm Plaster", "Cool Steel")
    assert tuple(stock.looks) == expected
    assert all("Rhino Filmic" not in name for name in stock.looks)

    edges_cls = installed("effects.finish.edges").edges.record
    pattern_cls = installed("effects.finish.patterns").pattern.record
    vignette_cls = installed("effects.optics.lens").vignette.record
    film_cls = installed("effects.formation.tone").film.record
    halation_cls = installed("effects.optics.glare").halation.record

    def record_types(look_name: str) -> tuple[type, ...]:
        return tuple(type(entry.record) for layer in stock.looks[look_name].structure.layers for entry in layer.effects)

    assert edges_cls in record_types("Cyanotype")
    assert pattern_cls in record_types("Newsprint")
    assert vignette_cls in record_types("Dusk")
    assert {film_cls, halation_cls} <= set(record_types("Film 500T"))

    assert settled(call_op(identity, installed("color.looks").apply_film_stock.key, {"stock": "Film Silver"})) == {"FINISHED"}
    film = installed("effects.formation.tone").film
    film_entries = tuple(film.entries(identity, camera_scene))
    assert len(film_entries) == 1
    values = inputs.valued(settled(inputs.captured(identity, film_entries[0])))
    assert values["stock"] == "Film Silver"

    exposure = installed("effects.grade.exposure")
    entry = place_effect(camera_scene, exposure.exposure, values={exposure.STOPS.key: 0.5})
    camera_scene.compositor_effects.active = entry
    stepped = settled(proof.stepped(identity, camera_scene))
    strip = settled(proof.STRIP.bound(identity)).struct(camera_scene)
    low, high = stepped.domain
    assert stepped.candidates(strip.count, strip.spread)[strip.count // 2] == pytest.approx(0.5)
    spread = 2 * (high - low) / stepped.span(1.0)
    assert not stepped.within_domain(spread)
    clamped = stepped.candidates(strip.count, spread)
    assert (clamped[0], clamped[-1]) == pytest.approx((low, high))


# --- [LUTS]


def test_luts_selected_filters_pointwise_plain_blend_and_closing_respects_formation(
    installed: Installed, identity: Identity, offered: OfferedEffects, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler
) -> None:
    """`selected` keeps render-enabled plain-blend pointwise entries, reports `OUTSIDE` faults for non-pointwise/mixed entries, and `closing` omits scene view when `Formation` is present."""
    faults_api = installed("rasm.records.faults")
    luts = installed("rasm.blender.render.color.luts")

    exposure_mod = installed("effects.grade.exposure")
    display_mod = installed("effects.formation.display")
    tone_mod = installed("effects.formation.tone")
    masks = installed("rasm.blender.render.compositor.masks")

    exp_entry = place_effect(camera_scene, exposure_mod.exposure, values={exposure_mod.STOPS.key: 1.0})
    disabled_exp = place_effect(camera_scene, exposure_mod.exposure, values={exposure_mod.STOPS.key: 2.0})
    disabled_exp.enable_for_render = False

    mixed_exp = place_effect(camera_scene, exposure_mod.exposure, values={installed("rasm.blender.render.compositor.inputs").path_key(masks.BLEND, masks.OPACITY): 0.5})
    spatial_entry = place_effect(camera_scene, exposure_mod.local_exposure)
    neutral_entry = place_effect(camera_scene, tone_mod.neutral)

    kept, faults = luts.selected(offered, identity, camera_scene, NOTHING)
    assert kept == (exp_entry, neutral_entry)
    assert all(fault.reason is faults_api.Reason.OUTSIDE for fault in faults)
    assert {fault.subject for fault in faults} == {mixed_exp.name, spatial_entry.name}

    tone_only, tone_faults = luts.selected(offered, identity, camera_scene, Some(frozenset({tone_mod.neutral.kind})))
    assert tone_only == (neutral_entry,)
    assert tone_faults == ()

    without_formation = luts.closing(offered, identity, camera_scene, (exp_entry, neutral_entry), formation_kind=display_mod.formation.kind)
    assert without_formation == Some(installed("rasm.blender.render.color.spaces").viewed(camera_scene))

    formation_entry = place_effect(camera_scene, display_mod.formation)
    with_formation = luts.closing(offered, identity, camera_scene, (exp_entry, formation_entry), formation_kind=display_mod.formation.kind)
    assert with_formation == NOTHING

    lattice = installed("rasm.imaging.color.luts").Lattice(size=5)
    samples = settled(lattice.samples())
    baked = sampler((exp_entry,), samples)
    assert_pixels_close(baked, samples * 2.0, rtol=1e-4, atol=1e-5, label="lut-sample-exposure")
    refused(offered.offering("nonexistent_effect"), faults_api.Reason.ABSENT)


# --- [RESPONSE]


@pytest.mark.usefixtures("sampler")
def test_tone_response_derives_log_window_renders_curve_and_handles_raw_config(
    installed: Installed, identity: Identity, offered: OfferedEffects, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, monkeypatch: pytest.MonkeyPatch
) -> None:
    """`ToneResponse` charts placed tone entries through its public `chart`/`fed`/`Job` flow across the compositing log window and falls back to `DEFAULT_TONE_WINDOW` on raw configs."""
    scopes = installed("rasm.blender.render.review.scopes")

    tone_mod = installed("effects.formation.tone")
    handlers_mod = installed("rasm.blender.ui.drawing.handlers")
    theme_mod = installed("rasm.blender.ui.resources.theme")
    areas_mod = installed("rasm.blender.ui.screens.areas")
    neutral_entry = place_effect(camera_scene, tone_mod.neutral)

    signal = handlers_mod.Signal()
    metrics = theme_mod.Metrics.read()
    response_row = installed("color.looks").tone_response
    attachment = response_row.attachment

    manager = bpy.context.window_manager
    assert manager is not None
    assert manager.windows
    window = manager.windows[0]
    editors = areas_mod.AreaQuery(space=type(window.screen.areas[0].spaces[0]))
    settled(attachment.read(identity, window.screen)).shown = True

    assert settled(response_row.chart(identity, metrics)) == NOTHING
    jobs = settled(response_row.fed(signal, editors, identity, bpy.context))
    assert len(jobs) == 1
    settled(jobs[0].run())

    shown = settled(response_row.chart(identity, metrics))
    chart = shown.value
    assert chart.caption == ("Tone Response",)
    assert len(chart.labels) == len(response_row.levels)

    label_ys = numpy.array([label.y for label in chart.labels], dtype=numpy.float32)
    assert numpy.all(numpy.diff(label_ys) > 0.0)
    assert settled(response_row.fed(signal, editors, identity, bpy.context)) == ()

    assert scopes.compositing_log_window(PyOpenColorIO.Config.CreateRaw()) == scopes.DEFAULT_TONE_WINDOW
    monkeypatch.setattr(PyOpenColorIO, "GetCurrentConfig", PyOpenColorIO.Config.CreateRaw)
    refused(response_row.fed(signal, editors, identity, bpy.context), installed("rasm.imaging.errors").ImagingReason.INVALID_SPACE)

    monkeypatch.undo()
    settled(offered.removed(identity, camera_scene, neutral_entry.name))
    assert settled(response_row.fed(signal, editors, identity, bpy.context)) == ()


# --- [CALIBRATION]


def test_chart_calibration_recovers_known_color_matrix_and_restores_primaries_through_compositor(
    installed: Installed, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler, ocio_config: PyOpenColorIO.Config
) -> None:
    """Fitting a ColorChecker transformed by a known 3x3 matrix recovers its exact inverse, and writing it into `Primaries` restores reference patches in the compositor."""
    calibration = installed("rasm.imaging.color.calibration")
    inputs = installed("rasm.blender.render.compositor.inputs")

    colorimetry_mod = installed("effects.grade.colorimetry")
    chart = calibration.PublishedChart.COLORCHECKER_CLASSIC
    reference = numpy.asarray(settled(chart.values(ocio_config)), dtype=numpy.float64)

    skew = numpy.array([[0.85, 0.12, 0.03], [0.05, 0.90, 0.05], [0.04, 0.08, 0.88]], dtype=numpy.float64)
    measured = (reference @ skew.T).astype(numpy.float64)
    pairs = tuple((tuple(map(float, m)), tuple(map(float, r))) for m, r in zip(measured, reference))
    fit = settled(calibration.Calibration.fit(pairs))
    recovered = numpy.asarray(fit.color_matrix, dtype=numpy.float64)
    numpy.testing.assert_allclose(recovered @ skew, numpy.eye(3), atol=1e-4)

    entry = place_effect(
        camera_scene,
        colorimetry_mod.primaries,
        values={
            inputs.path_key(colorimetry_mod.REMAP): colorimetry_mod.MIXER.item.name,
            **{inputs.path_key(socket): tuple(map(float, row)) for socket, row in zip(colorimetry_mod.MIXER.inputs, fit.color_matrix)},
        },
    )
    patch_plane = numpy.concatenate((measured.reshape(4, 6, 3), numpy.ones((4, 6, 1))), axis=-1).astype(numpy.float32)
    corrected = sampler((entry,), patch_plane)
    assert_pixels_close(corrected[..., :3], reference.reshape(4, 6, 3).astype(numpy.float32), rtol=0.0, atol=2e-3, label="calibration-primaries")


# --- [METERING]


def test_auto_exposure_meters_exact_stops_enforces_dead_band_and_refuses_missing_exposure(
    installed: Installed, identity: Identity, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, call_op: CallOp
) -> None:
    """`AutoExposure.consumed` recovers exact `-log2(L / GRAY) + bias` stops; `stepped` respects dead band & speed; `meter_exposure` refuses `ABSENT` with no `Exposure` entry."""
    entries = installed("rasm.blender.render.compositor.entries")
    metering = installed("review.metering")

    exposure_mod = installed("effects.grade.exposure")
    tone_mod = installed("effects.formation.tone")
    auto_exposure = metering.AutoExposure

    with pytest.raises(RuntimeError, match="exposure"):
        raised(call_op(identity, metering.meter_exposure.key))

    exp_entry = place_effect(camera_scene, exposure_mod.exposure, values={exposure_mod.STOPS.key: 0.0})
    neutral_entry = place_effect(camera_scene, tone_mod.neutral)
    spatial_entry = place_effect(camera_scene, exposure_mod.local_exposure)

    assert auto_exposure.viewport_entries(identity, camera_scene) == (neutral_entry,)
    assert spatial_entry not in auto_exposure.viewport_entries(identity, camera_scene)

    settings = settled(auto_exposure.attachment.read(identity, camera_scene))
    settings.bias = 0.5
    settings.use_region = False

    gray = installed("rasm.imaging.color.processors").GRAY
    level = float(gray * (2.0 ** (-1.75)))
    plane = uniform_rgba((level, level, level), shape=(8, 8))
    image_file = installed("rasm.imaging.files.images").ImageFile(pixels=plane, colorspace=PyOpenColorIO.ROLE_SCENE_LINEAR)
    settled(auto_exposure.consumed(identity, camera_scene, exp_entry, image_file))
    measured_stops = settled(exposure_mod.gain(identity, camera_scene))
    assert measured_stops == pytest.approx(2.25, abs=1e-4)

    settings.use_follow = True
    settings.follow.band = 0.2
    settings.follow.speed = 0.5
    handle = installed("rasm.blender.data.ids.references").Handle.of(camera_scene)
    readings = metering.READINGS[identity]

    inside_token = object()
    readings[handle] = (inside_token, 2.35)
    settled(auto_exposure.stepped(identity, handle, inside_token))
    assert settled(exposure_mod.gain(identity, camera_scene, enabled=entries.Enabled.PREVIEW)) == pytest.approx(2.25, abs=1e-4)

    outside_token = object()
    readings[handle] = (outside_token, 3.25)
    settled(auto_exposure.stepped(identity, handle, outside_token))
    assert settled(exposure_mod.gain(identity, camera_scene, enabled=entries.Enabled.PREVIEW)) == pytest.approx(2.75, abs=1e-4)

    readings.clear()


# --- [RESULTS]


def test_frame_charts_capture_and_history_view_includes_scene_exposure_gain(
    installed: Installed, identity: Identity, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, tmp_path: Path, ocio_config: PyOpenColorIO.Config
) -> None:
    """Frame charts track a captured render slot and its clipping. History view incorporates scene exposure."""
    results = installed("review.results")

    exposure_mod = installed("effects.grade.exposure")
    charts = next(row for row in results.rows if isinstance(row, results.FrameCharts))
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
    slot = results.shown_slot(camera_scene, editor)
    assert slot is not None

    def framed() -> object:
        with bpy.context.temp_override(window=window, area=area, scene=camera_scene):
            captured: object = settled(charts.read(identity, lambda _: True, lambda _switches, frame: Ok(Some(frame.source.pixels))))
            return captured

    assert framed() == NOTHING

    linear = ocio_config.getColorSpace(PyOpenColorIO.ROLE_SCENE_LINEAR).getName()
    plane = uniform_rgba((0.25, 0.25, 0.25))
    exr_path = tmp_path / "captured.exr"
    settled(installed("rasm.imaging.files.images").ImageFile(pixels=plane, colorspace=linear).written(exr_path, installed("rasm.imaging.files.formats").Storage(), {}, ocio_config))
    multilayer = settled(installed("rasm.imaging.files.multilayer").Multilayer.read(exr_path))
    frames = installed("rasm.blender.render.outputs.frames")
    stored = frames.CompletedRender.stored(multilayer, ocio_config, space=Some(linear), raw=Some(frames.RenderSource(space=linear)))
    completed = msgspec.structs.replace(stored, slot_name=slot[1])
    consumer = settled(charts.captured(identity, camera_scene, ocio_config))
    settled(consumer(completed))

    capture = framed()
    assert isinstance(capture, Some)
    assert isinstance(capture.value, numpy.ndarray)
    assert capture.value.dtype == numpy.dtype(numpy.float32)
    assert_pixels_close(numpy.asarray(capture.value, dtype=numpy.float32), plane, rtol=0.0, atol=0.0, label="captured-frame")
    with bpy.context.temp_override(window=window, area=area, scene=camera_scene):
        clipping = results.clipping(identity, bpy.context)
        assert isinstance(clipping, Some)
        assert clipping.value.high_union_count == clipping.value.low_union_count == 0

    base_view = settled(results.history.view(identity, camera_scene))
    place_effect(camera_scene, exposure_mod.exposure, values={exposure_mod.STOPS.key: 1.5})
    boosted_view = settled(results.history.view(identity, camera_scene))
    assert boosted_view.exposure == pytest.approx(base_view.exposure + 1.5, abs=1e-5)
