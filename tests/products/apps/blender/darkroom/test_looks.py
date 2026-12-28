"""Looks as other programs get them: film views of an OpenColorIO configuration, corrections and tables."""

from pathlib import Path

import bpy
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import pytest

from rasm.addons.addon import Addon
from rasm.blender_host.compositing import EffectPlacement, PreviewSampler
from rasm.blender_host.pixels import assert_pixels_close
from rasm.blender_host.plugin import Extension
from rasm.compositing.effects.color.cdl import CDL
from rasm.compositing.effects.color.exposure import Exposure
from rasm.compositing.effects.declaration import Entry
from rasm.compositing.effects.film.stocks import STOCKS
from rasm.compositing.operations.blending import Blend, BlendMask
from rasm.datablocks.operators import call_operator
from rasm.image_data.color import display_view, working_space
from rasm.testing.outcomes import settled

# --- [VALUES] ---------------------------------------------------------------------------

LINEAR = PyOpenColorIO.ROLE_SCENE_LINEAR
LIGHT = numpy.array(((0.18, 0.18, 0.18), (0.5, 0.2, 0.08), (0.04, 0.25, 0.7), (2.0, 1.0, 0.5)), dtype=numpy.float32)

# --- [OPERATIONS] -----------------------------------------------------------------------


def _processed(config: PyOpenColorIO.Config, operation: PyOpenColorIO.Transform, /) -> NDArray[numpy.float32]:
    colors = LIGHT.copy()
    config.getProcessor(operation).getDefaultCPUProcessor().applyRGB(colors)
    return colors


def _read(config: PyOpenColorIO.Config, path: Path, /) -> NDArray[numpy.float32]:
    return _processed(config, PyOpenColorIO.FileTransform(src=str(path), interpolation=PyOpenColorIO.INTERP_BEST))


# --- [TESTS] ----------------------------------------------------------------------------


def test_installed_film_views_show_each_stock_and_leave_with_the_configuration(extension: Extension, addon: Addon, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """A program reading the configuration develops light as each stock does. Removing it leaves no folder, so Blender starts with its own again."""
    install = extension.module("looks.commands").film_install
    monkeypatch.setenv("BLENDER_USER_DATAFILES", str(tmp_path))
    folder = install.config.folder
    assert folder.resolve().is_relative_to(tmp_path.resolve()), folder

    settled(call_operator(addon.name(bpy.types.Operator, install.installing.key), {}))
    config = PyOpenColorIO.Config.CreateFromFile(str(folder / "config.ocio"))
    for name, stock in STOCKS.items():
        view = PyOpenColorIO.DisplayViewTransform(src=LINEAR, display="sRGB", view=name)
        shown = _processed(config, PyOpenColorIO.GroupTransform([view, PyOpenColorIO.ColorSpaceTransform(src="sRGB", dst=LINEAR)]))
        assert_pixels_close(shown, settled(stock.developed(LIGHT)), atol=1.5e-2, label=name)

    settled(call_operator(addon.name(bpy.types.Operator, install.removing.key), {}))
    assert not folder.exists()


@pytest.mark.parametrize("suffix, form, options", [("cc", "ColorCorrection", {}), ("cube", "resolve_cube", {"spacing": "Logarithmic", "size": 65})])
def test_an_exported_correction_gives_other_programs_its_colors(
    extension: Extension,
    addon: Addon,
    place_effect: EffectPlacement,
    camera_scene: bpy.types.Scene,
    ocio_config: PyOpenColorIO.Config,
    tmp_path: Path,
    suffix: str,
    form: str,
    options: dict[str, str | int],
) -> None:
    """The file of the correction itself and a table spaced in stops, which channels that never mix once left without its spacing, give what the correction does."""
    correction, path = extension.vendored(CDL)(slope=(1.1, 0.9, 1.0), offset=(0.02, 0.0, -0.01), power=(1.1, 0.9, 1.0)), tmp_path / f"grade.{suffix}"
    placed = settled(place_effect.on(camera_scene).place(extension.vendored(Entry)(correction)))
    settled(call_operator(addon.name(bpy.types.Operator, "export_cdl"), {"filepath": str(path), "name": placed.owner.name, "format": form, **options}))
    expected = _processed(ocio_config, PyOpenColorIO.CDLTransform(slope=[1.1, 0.9, 1.0], offset=[0.02, 0.0, -0.01], power=[1.1, 0.9, 1.0]))
    assert_pixels_close(_read(ocio_config, path), expected, rtol=1.5e-2, atol=2e-3)


def test_a_saved_look_returns_its_effects_and_shows_other_programs_the_same_picture(
    extension: Extension, addon: Addon, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler, ocio_config: PyOpenColorIO.Config, tmp_path: Path
) -> None:
    """A look file and a baked table take scene light to the picture of the scene, without an effect renders leave out, and name the masked one and the grain they cannot hold."""
    commands, effects = extension.module("looks.commands"), place_effect.on(camera_scene)
    color = extension.module("rasm.compositing.effects.color.exposure")
    exposed = place_effect(camera_scene, color.exposure, values={"stops": 1.0})
    place_effect(camera_scene, color.exposure, values={"stops": 2.0}).enable_for_render = False
    masked = extension.vendored(Blend)(masks=(extension.vendored(BlendMask)(),))
    settled(effects.place(extension.vendored(Entry)(extension.vendored(Exposure)(stops=3.0), blend=masked)))
    toned = place_effect(camera_scene, extension.module("rasm.compositing.effects.color.primary").tonal_zones, values={"contrast": 1.2, "blend_opacity": 0.5})
    place_effect(camera_scene, extension.module("rasm.compositing.effects.film.grain").film_grain)

    look, cube = tmp_path / "dusk.clf", tmp_path / "dusk.cube"
    assert settled(commands.look_files.write(addon, camera_scene, look)) == ("Exposure", "Film Grain")
    settled(call_operator(addon.name(bpy.types.Operator, commands.lut_export.baking.key), {"filepath": str(cube), "format": "resolve_cube", "spacing": "Logarithmic", "size": 65}))

    plane = numpy.tile(numpy.concatenate((LIGHT, numpy.ones((4, 1), dtype=numpy.float32)), axis=1), (4, 1, 1))
    graded = sampler((exposed, toned), plane)[0, :, :3].astype(numpy.float32)
    shown = settled(extension.vendored(display_view)(camera_scene).form(ocio_config, graded, extension.vendored(working_space)()))
    for path in (look, cube):
        assert_pixels_close(_read(ocio_config, path), shown, atol=1e-2, label=path.suffix)

    saved = settled(commands.look_files.of(addon, camera_scene)).effects
    for held in effects.entries():
        settled(effects.remove(held.owner.name))
    settled(commands.look_files.give(addon, camera_scene, settled(commands.look_files.read(look))))
    assert settled(commands.look_files.of(addon, camera_scene)).effects == saved
