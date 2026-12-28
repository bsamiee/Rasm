"""Film stocks, and looks as other programs get them: views of an OpenColorIO configuration and tables."""

from pathlib import Path

import bpy
from msgspec.structs import replace
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import pytest

from rasm.addons.addon import Addon
from rasm.addons.screens.areas import AreaQuery
from rasm.blender_host.compositing import EffectPlacement
from rasm.blender_host.pixels import assert_pixels_close
from rasm.blender_host.plugin import Extension
from rasm.compositing.effects.color.cdl import CDL
from rasm.compositing.effects.declaration import Entry
from rasm.compositing.effects.film.stocks import STOCKS
from rasm.compositing.operations.blending import Blend, BlendMask
from rasm.datablocks.operators import call_operator
from rasm.image_data.color import display_view
from rasm.rasters.errors import RasterReason
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [VALUES] ---------------------------------------------------------------------------

LINEAR = PyOpenColorIO.ROLE_SCENE_LINEAR
LIGHT = numpy.array(((0.18, 0.18, 0.18), (0.5, 0.2, 0.08), (0.04, 0.25, 0.7), (2.0, 1.0, 0.5)), dtype=numpy.float32)

# --- [OPERATIONS] -----------------------------------------------------------------------


def _processed(config: PyOpenColorIO.Config, operation: PyOpenColorIO.Transform, /) -> NDArray[numpy.float32]:
    colors = LIGHT.copy()
    config.getProcessor(operation).getDefaultCPUProcessor().applyRGB(colors)
    return colors


# --- [TESTS] ----------------------------------------------------------------------------


def test_installed_film_views_show_each_stock_and_leave_with_the_configuration(
    extension: Extension, addon: Addon, ocio_config: PyOpenColorIO.Config, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """A program reading the configuration develops light as each stock does. Removing it leaves no folder, so Blender starts with its own again."""
    install = extension.module("looks.commands").film_install
    monkeypatch.setenv("BLENDER_USER_DATAFILES", str(tmp_path))
    folder = install.config.folder
    assert folder.resolve().is_relative_to(tmp_path.resolve()), folder

    settled(call_operator(addon.name(bpy.types.Operator, install.installing.key), {}))
    config = PyOpenColorIO.Config.CreateFromFile(str(folder / "config.ocio"))
    assert set(config.getViewTransformNames()) - set(ocio_config.getViewTransformNames()) == set(STOCKS)
    for name, stock in STOCKS.items():
        view = PyOpenColorIO.DisplayViewTransform(src=LINEAR, display="sRGB", view=name)
        shown = _processed(config, PyOpenColorIO.GroupTransform([view, PyOpenColorIO.ColorSpaceTransform(src="sRGB", dst=LINEAR)]))
        assert_pixels_close(shown, settled(stock.developed(LIGHT)), atol=1.5e-2, label=name)

    settled(call_operator(addon.name(bpy.types.Operator, install.removing.key), {}))
    assert not folder.exists()


def test_a_film_stock_is_chosen_by_name_and_a_test_strip_steps_the_active_effect(extension: Extension, addon: Addon, place_effect: EffectPlacement, camera_scene: bpy.types.Scene) -> None:
    """The stock develops the picture. A strip has the exposure of now in its middle, and one wider than the control ends where the control does."""
    settled(call_operator(addon.name(bpy.types.Operator, extension.module("looks.commands").apply_film_stock.key), {"stock": "Film Silver"}))
    stocks = extension.module("rasm.compositing.effects.film.stocks")
    (placed,) = place_effect.on(camera_scene).entries(stocks.film_stock)
    assert settled(placed.read()).record.negative.density == pytest.approx(stocks.STOCKS["Film Silver"].negative.density)

    exposure = extension.module("rasm.compositing.effects.color.exposure").exposure
    camera_scene.compositor_effects.active = place_effect(camera_scene, exposure, values={"stops": 0.5})
    strip = settled(extension.module("rasm.review.slices").STRIP.read(addon, camera_scene))
    stepped = settled(extension.module("review").comparison.stepped(addon, camera_scene))
    assert stepped.values(strip.count, strip.spread)[strip.count // 2] == pytest.approx(0.5)
    low, high = stepped.socket.min_value, stepped.socket.max_value
    first, *_, last = stepped.values(strip.count, 2.0 * (high - low))
    assert (first, last) == pytest.approx((low, high))


def test_a_table_takes_the_effects_that_color_pixels_by_themselves(extension: Extension, addon: Addon, place_effect: EffectPlacement, camera_scene: bpy.types.Scene) -> None:
    """Those running in renders at any opacity, with the reason why another is left out. It ends in the view of the scene until an effect forms the picture."""
    color, chain = extension.module("rasm.compositing.effects.color.exposure"), extension.module("looks.commands").colors
    exposed = place_effect(camera_scene, color.exposure, values={"stops": 1.0})
    place_effect(camera_scene, color.exposure, values={"stops": 2.0}).enable_for_render = False
    mixed = place_effect(camera_scene, color.exposure, values={"stops": 1.0, "blend_opacity": 0.5})
    blend = extension.vendored(Blend)(masks=(extension.vendored(BlendMask)(),))
    masked = settled(place_effect.on(camera_scene).place(extension.vendored(Entry)(color.exposure.record(), blend=blend))).owner
    spatial = place_effect(camera_scene, color.local_exposure)
    neutral = extension.module("rasm.compositing.effects.color.tone").neutral
    toned = place_effect(camera_scene, neutral)

    steps = chain.steps(addon, camera_scene)
    assert steps.entries == (exposed, mixed, toned)
    assert all(fault.reason is extension.vendored(Reason).OUTSIDE for fault in steps.left)
    assert [name for fault in steps.left for name in (masked.name, spatial.name) if name in fault.message] == [masked.name, spatial.name]
    assert steps.view == extension.vendored(display_view)(camera_scene)
    assert replace(chain, kinds=frozenset({neutral.kind})).steps(addon, camera_scene).entries == (toned,)
    place_effect(camera_scene, extension.module("rasm.compositing.effects.color.display").view_transform)
    assert chain.steps(addon, camera_scene).view is None


def test_the_tone_response_charts_the_running_tone_mapper_once_a_screen_shows_it(
    extension: Extension, addon: Addon, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, monkeypatch: pytest.MonkeyPatch
) -> None:
    """The same chart is asked for until an effect changes, with its levels upward. Without a tone mapper there is none, and a configuration without scene light refuses one."""
    neutral = place_effect(camera_scene, extension.module("rasm.compositing.effects.color.tone").neutral)
    response = replace(extension.module("looks.commands").tone_response, editors=extension.vendored(AreaQuery)())
    manager = bpy.context.window_manager
    assert manager is not None
    assert settled(response.requests(addon, bpy.context)) == {}
    settled(response.attachment.read(addon, manager.windows[0].screen)).shown = True
    asked = settled(response.requests(addon, bpy.context))
    assert settled(response.requests(addon, bpy.context)) == asked
    ((scene, request),) = asked.items()
    assert scene == camera_scene.session_uid

    chart = settled(response.plot(addon, scene, request))
    assert chart.caption == ("Tone Response",)
    assert len(chart.labels) == len(response.levels)
    assert numpy.all(numpy.diff([label.y for label in chart.labels]) > 0.0)

    with monkeypatch.context() as raw:
        raw.setattr(PyOpenColorIO, "GetCurrentConfig", PyOpenColorIO.Config.CreateRaw)
        refused(response.requests(addon, bpy.context), extension.vendored(RasterReason).INVALID_SPACE)
    settled(place_effect.on(camera_scene).remove(neutral.name))
    assert settled(response.requests(addon, bpy.context)) == {}


def test_an_exported_table_gives_other_programs_the_colors_of_the_correction(
    extension: Extension, addon: Addon, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, ocio_config: PyOpenColorIO.Config, tmp_path: Path
) -> None:
    """A cube spaced in stops, which channels that never mix once left without its spacing."""
    correction, path = extension.vendored(CDL)(slope=(1.1, 0.9, 1.0), offset=(0.02, 0.0, -0.01), power=(1.1, 0.9, 1.0)), tmp_path / "grade.cube"
    placed = settled(place_effect.on(camera_scene).place(extension.vendored(Entry)(correction)))
    table = {"format": "resolve_cube", "spacing": "Logarithmic", "size": 65}
    settled(call_operator(addon.name(bpy.types.Operator, "export_cdl"), {"filepath": str(path), "name": placed.owner.name, **table}))
    expected = _processed(ocio_config, PyOpenColorIO.CDLTransform(slope=[1.1, 0.9, 1.0], offset=[0.02, 0.0, -0.01], power=[1.1, 0.9, 1.0]))
    assert_pixels_close(_processed(ocio_config, PyOpenColorIO.FileTransform(src=str(path), interpolation=PyOpenColorIO.INTERP_BEST)), expected, rtol=1.5e-2, atol=2e-3)
