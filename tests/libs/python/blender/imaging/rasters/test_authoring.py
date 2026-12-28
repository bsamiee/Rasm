"""OCIO configuration authoring: CLF table extraction, inactive families, view retention, archives, and atomic installs."""

import pathlib

import numpy
import PyOpenColorIO

from rasm.rasters.color.authoring import ConfigBuild
from rasm.testing.outcomes import settled

# --- [FIXTURES] -------------------------------------------------------------------------


def _lut_view(name: str, gamma: float) -> PyOpenColorIO.ViewTransform:
    table = PyOpenColorIO.Lut3DTransform(gridSize=5)
    table.setData(numpy.power(table.getData(), gamma))
    return PyOpenColorIO.ViewTransform(PyOpenColorIO.REFERENCE_SPACE_SCENE, name=name, fromReference=PyOpenColorIO.GroupTransform([table]))


def _view_stage(config: PyOpenColorIO.Config, name: str, /) -> PyOpenColorIO.Transform:
    """The transform a view the config holds runs from its reference space."""
    view = config.getViewTransform(name)
    assert view is not None
    stage = view.getTransform(PyOpenColorIO.VIEWTRANSFORM_DIR_FROM_REFERENCE)
    assert stage is not None
    return stage


# --- [TESTS] ----------------------------------------------------------------------------


def test_staged_extracts_inline_luts_to_clf_filters_inactive_families_and_evaluates_identically(ocio_config: PyOpenColorIO.Config, tmp_path: pathlib.Path) -> None:
    """Staged configs move inline LUTs into CLF FileTransforms, deactivate requested families, and preserve math."""
    view = _lut_view("CustomGamma", 0.85)
    look = PyOpenColorIO.Look(name="WarmLook", processSpace="ACEScg", transform=PyOpenColorIO.MatrixTransform.Scale([1.1, 1.0, 0.9, 1.0]))
    build = ConfigBuild(view_transforms=(view,), looks=(look,), inactive=frozenset({"Utility"}))

    stage = tmp_path / "stage"
    stage.mkdir()
    merged = settled(build.staged(ocio_config, stage))
    assert (merged.getMajorVersion(), merged.getMinorVersion()) == (2, 5)

    assert "WarmLook" in merged.getLookNames()
    utility_spaces = tuple(s.getName() for s in merged.getColorSpaces(PyOpenColorIO.SEARCH_REFERENCE_SPACE_ALL, PyOpenColorIO.COLORSPACE_ALL) if s.getFamily() == "Utility")
    assert utility_spaces
    assert all(map(merged.isInactiveColorSpace, utility_spaces))

    probes = numpy.array([[0.25, 0.5, 0.75], [0.75, 0.25, 0.0]], dtype=numpy.float32)
    direct = numpy.power(probes, 0.85)
    assert len(tuple(stage.glob("*.clf"))) == 1
    staged_out = probes.copy()
    merged.getProcessor(_view_stage(merged, "CustomGamma")).getDefaultCPUProcessor().applyRGB(staged_out)
    numpy.testing.assert_allclose(staged_out, direct, atol=1e-4)


def test_keeping_retains_prior_custom_views_without_overwriting_new_ones(ocio_config: PyOpenColorIO.Config, tmp_path: pathlib.Path) -> None:
    """Retaining prior custom views resolves them inline in order while letting self override matching names."""
    prior_stage = tmp_path / "prior"
    prior_stage.mkdir()
    prior_build = ConfigBuild(view_transforms=(_lut_view("LegacyView", 0.7), _lut_view("SharedView", 0.6)))
    prior = settled(prior_build.staged(ocio_config, prior_stage))

    replacement = _lut_view("SharedView", 0.9)
    added = _lut_view("FreshView", 0.8)
    kept_build = settled(ConfigBuild(view_transforms=(replacement, added)).keeping(ocio_config, prior))
    assert tuple(vt.getName() for vt in kept_build.view_transforms) == ("LegacyView", "SharedView", "FreshView")

    next_stage = tmp_path / "next"
    next_stage.mkdir()
    merged = settled(kept_build.staged(ocio_config, next_stage))
    assert len(tuple(next_stage.glob("*.clf"))) == 3
    probes = numpy.array([[0.25, 0.5, 0.75]], dtype=numpy.float32)
    cases = (("LegacyView", 0.7), ("SharedView", 0.9), ("FreshView", 0.8))
    for name, gamma in cases:
        transformed = probes.copy()
        merged.getProcessor(_view_stage(merged, name)).getDefaultCPUProcessor().applyRGB(transformed)
        numpy.testing.assert_allclose(transformed, numpy.power(probes, gamma), atol=1e-4, err_msg=name)


def test_absorbed_archived_and_installed_produce_reopenable_configs(ocio_config: PyOpenColorIO.Config, tmp_path: pathlib.Path) -> None:
    """Source configs absorb cleanly; .ocioz archives and atomic folder installs reopen and evaluate identically."""
    src_cfg = PyOpenColorIO.Config()
    src_cfg.setVersion(2, 0)
    ref = PyOpenColorIO.ColorSpace(PyOpenColorIO.REFERENCE_SPACE_SCENE, name="lin_rec709_scene")
    extra = PyOpenColorIO.ColorSpace(PyOpenColorIO.REFERENCE_SPACE_SCENE, name="ScaledRec709", toReference=PyOpenColorIO.MatrixTransform.Scale([2.0, 0.5, 1.25, 1.0]))
    src_cfg.addColorSpace(ref)
    src_cfg.addColorSpace(extra)
    src_cfg.setRole(PyOpenColorIO.ROLE_REFERENCE, "lin_rec709_scene")
    source_dir = tmp_path / "source"
    source_dir.mkdir()
    src_file = source_dir / "extra.ocio"
    src_file.write_text(src_cfg.serialize(), encoding="utf-8")

    build = ConfigBuild(view_transforms=(_lut_view("PackView", 0.8),), sources=(src_file,))
    archive_path = tmp_path / "pack.ocioz"
    assert settled(build.archived(ocio_config, archive_path)) == archive_path
    from_archive = PyOpenColorIO.Config.CreateFromFile(str(archive_path))

    install_dir = tmp_path / "installed"
    install_dir.mkdir()
    stale = install_dir / "stale.txt"
    stale.write_text("remove me", encoding="utf-8")
    installed_ocio = settled(build.installed(ocio_config, install_dir))
    assert installed_ocio == install_dir / "config.ocio"
    assert not stale.exists()
    from_disk = PyOpenColorIO.Config.CreateFromFile(str(installed_ocio))

    probes = numpy.array([[0.25, 0.5, 0.75]], dtype=numpy.float32)
    for config in (from_archive, from_disk):
        transferred = probes.copy()
        config.getProcessor("ScaledRec709", "lin_rec709_scene").getDefaultCPUProcessor().applyRGB(transferred)
        numpy.testing.assert_allclose(transferred, probes * [2.0, 0.5, 1.25], atol=1e-5)
        transformed = probes.copy()
        config.getProcessor(_view_stage(config, "PackView")).getDefaultCPUProcessor().applyRGB(transformed)
        numpy.testing.assert_allclose(transformed, numpy.power(probes, 0.8), atol=1e-5)
