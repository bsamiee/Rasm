"""OpenColorIO configurations merged, archived and installed with their tables as files of their own."""

import pathlib
from typing import Final

import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.rasters.color.authoring import ConfigBuild
from rasm.rasters.color.processors import WorkingSpace
from rasm.testing.outcomes import settled

# --- [VALUES] ---------------------------------------------------------------------------

PROBES: Final = numpy.array([[0.25, 0.5, 0.75]], dtype=numpy.float32)

# --- [OPERATIONS] -----------------------------------------------------------------------


def _gamma_view(name: str, gamma: float, /) -> PyOpenColorIO.ViewTransform:
    table = PyOpenColorIO.Lut3DTransform(gridSize=5)
    table.setData(numpy.power(table.getData(), gamma))
    return PyOpenColorIO.ViewTransform(PyOpenColorIO.REFERENCE_SPACE_SCENE, name=name, fromReference=PyOpenColorIO.GroupTransform([table]))


def _formed(config: PyOpenColorIO.Config, name: str, /) -> NDArray[numpy.float32]:
    """Sends the probes through a view the config holds."""
    view = config.getViewTransform(name)
    assert view is not None
    stage = view.getTransform(PyOpenColorIO.VIEWTRANSFORM_DIR_FROM_REFERENCE)
    assert stage is not None
    formed = PROBES.copy()
    config.getProcessor(stage).getDefaultCPUProcessor().applyRGB(formed)
    return formed


# --- [TESTS] ----------------------------------------------------------------------------


def test_installing_again_keeps_the_views_added_before(ocio_config: PyOpenColorIO.Config, tmp_path: pathlib.Path) -> None:
    """An installation replaces the folder, so an earlier view comes along with its table, and gives way to a new one of its name."""
    folder = tmp_path / "color"
    folder.mkdir()
    earlier = ConfigBuild(view_transforms=(_gamma_view("Legacy", 0.7), _gamma_view("Shared", 0.6)))
    prior = PyOpenColorIO.Config.CreateFromFile(str(settled(earlier.installed(ocio_config, folder))))

    build = settled(ConfigBuild(view_transforms=(_gamma_view("Shared", 0.9), _gamma_view("Fresh", 0.8))).keeping(ocio_config, prior))
    config = PyOpenColorIO.Config.CreateFromFile(str(settled(build.installed(ocio_config, folder))))
    assert len(tuple(folder.glob("*.clf"))) == 3
    for name, gamma in (("Legacy", 0.7), ("Shared", 0.9), ("Fresh", 0.8)):
        numpy.testing.assert_allclose(_formed(config, name), PROBES**gamma, atol=1e-4, err_msg=name)


def test_an_archive_and_a_folder_open_as_the_config_they_were_built_from(ocio_config: PyOpenColorIO.Config, tmp_path: pathlib.Path) -> None:
    """Both hold the views, hidden families and interop IDs of the base, and the spaces of another config."""
    other = PyOpenColorIO.Config()
    other.setVersion(2, 0)
    other.addColorSpace(PyOpenColorIO.ColorSpace(PyOpenColorIO.REFERENCE_SPACE_SCENE, name="lin_rec709_scene"))
    other.addColorSpace(PyOpenColorIO.ColorSpace(PyOpenColorIO.REFERENCE_SPACE_SCENE, name="Scaled", toReference=PyOpenColorIO.MatrixTransform.Scale([2.0, 0.5, 1.25, 1.0])))
    other.setRole(PyOpenColorIO.ROLE_REFERENCE, "lin_rec709_scene")
    source = tmp_path / "other" / "extra.ocio"
    source.parent.mkdir()
    source.write_text(other.serialize(), encoding="utf-8")

    build = ConfigBuild(view_transforms=(_gamma_view("Pack", 0.8),), inactive=frozenset({"Utility"}), sources=(source,))
    folder = tmp_path / "installed"
    folder.mkdir()
    for path in (settled(build.archived(ocio_config, tmp_path / "pack.ocioz")), settled(build.installed(ocio_config, folder))):
        config = PyOpenColorIO.Config.CreateFromFile(str(path))
        numpy.testing.assert_allclose(_formed(config, "Pack"), PROBES**0.8, atol=1e-5)
        scaled = PROBES.copy()
        config.getProcessor("Scaled", "lin_rec709_scene").getDefaultCPUProcessor().applyRGB(scaled)
        numpy.testing.assert_allclose(scaled, PROBES * [2.0, 0.5, 1.25], atol=1e-5)
        spaces = config.getColorSpaces(PyOpenColorIO.SEARCH_REFERENCE_SPACE_ALL, PyOpenColorIO.COLORSPACE_ALL)
        hidden = [space.getName() for space in spaces if space.getFamily() == "Utility"]
        assert hidden
        assert all(map(config.isInactiveColorSpace, hidden))
        assert settled(WorkingSpace(name="none", interop_id="lin_ap1_scene").space_name(config)) == "ACEScg"
