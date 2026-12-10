"""OCIO configuration authoring: CLF table extraction, inactive families, view retention, archives, and atomic installs."""

import pathlib

import numpy as np
import PyOpenColorIO

from rasm_imaging import ConfigBuild, converted, Lattice, Uniform
from rasm_testing import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _lut_view(name: str, gamma: float) -> PyOpenColorIO.ViewTransform:
    lattice = Lattice(size=5, spacing=Uniform())
    nodes = settled(lattice.samples())
    table = lattice.transform(np.power(np.clip(nodes, 0.0, 1.0), gamma).astype(np.float32))
    return PyOpenColorIO.ViewTransform(
        PyOpenColorIO.REFERENCE_SPACE_SCENE,
        name=name,
        fromReference=PyOpenColorIO.GroupTransform([table]),
    )


def test_staged_extracts_inline_luts_to_clf_filters_inactive_families_and_evaluates_identically(tmp_path: pathlib.Path) -> None:
    """Staged configs move inline LUTs into CLF FileTransforms, deactivate requested families, and preserve math."""
    base = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    view = _lut_view("CustomGamma", 0.85)
    look = PyOpenColorIO.Look(name="WarmLook", processSpace="ACEScg", transform=PyOpenColorIO.MatrixTransform.Scale([1.1, 1.0, 0.9, 1.0]))
    build = ConfigBuild(view_transforms=(view,), looks=(look,), inactive=frozenset({"Utility"}))

    stage = tmp_path / "stage"
    stage.mkdir()
    merged = settled(build.staged(base, stage))

    clf_files = tuple(stage.glob("*.clf"))
    assert len(clf_files) == 1
    assert "CustomGamma" in merged.getViewTransformNames()
    assert "WarmLook" in merged.getLookNames()
    utility_spaces = [s.getName() for s in merged.getColorSpaces(PyOpenColorIO.SEARCH_REFERENCE_SPACE_ALL, PyOpenColorIO.COLORSPACE_ALL) if s.getFamily() == "Utility"]
    assert len(utility_spaces) > 0
    assert all(merged.isInactiveColorSpace(name) for name in utility_spaces)

    probes = np.array([[0.2, 0.4, 0.6], [0.7, 0.3, 0.1]], dtype=np.float32)
    direct = settled(converted(base, view.getTransform(PyOpenColorIO.VIEWTRANSFORM_DIR_FROM_REFERENCE), probes))
    staged_out = settled(converted(merged, merged.getViewTransform("CustomGamma").getTransform(PyOpenColorIO.VIEWTRANSFORM_DIR_FROM_REFERENCE), probes))
    np.testing.assert_allclose(staged_out, direct, atol=1e-4)


def test_keeping_retains_prior_custom_views_without_overwriting_new_ones(tmp_path: pathlib.Path) -> None:
    """Retaining prior custom views resolves them inline in order while letting self override matching names."""
    base = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    prior_stage = tmp_path / "prior"
    prior_stage.mkdir()
    prior_build = ConfigBuild(view_transforms=(_lut_view("LegacyView", 0.7), _lut_view("SharedView", 0.6)))
    prior = settled(prior_build.staged(base, prior_stage))

    replacement = _lut_view("SharedView", 0.9)
    added = _lut_view("FreshView", 0.8)
    kept_build = settled(ConfigBuild(view_transforms=(replacement, added)).keeping(base, prior))
    names = tuple(vt.getName() for vt in kept_build.view_transforms)
    assert names == ("LegacyView", "SharedView", "FreshView")

    next_stage = tmp_path / "next"
    next_stage.mkdir()
    merged = settled(kept_build.staged(base, next_stage))
    assert len(tuple(next_stage.glob("*.clf"))) == 3
    probes = np.array([[0.25, 0.5, 0.75]], dtype=np.float32)
    legacy_before = settled(converted(prior, prior.getViewTransform("LegacyView").getTransform(PyOpenColorIO.VIEWTRANSFORM_DIR_FROM_REFERENCE), probes))
    legacy_after = settled(converted(merged, merged.getViewTransform("LegacyView").getTransform(PyOpenColorIO.VIEWTRANSFORM_DIR_FROM_REFERENCE), probes))
    np.testing.assert_allclose(legacy_after, legacy_before, atol=1e-4)

    shared_expected = settled(converted(base, replacement.getTransform(PyOpenColorIO.VIEWTRANSFORM_DIR_FROM_REFERENCE), probes))
    shared_actual = settled(converted(merged, merged.getViewTransform("SharedView").getTransform(PyOpenColorIO.VIEWTRANSFORM_DIR_FROM_REFERENCE), probes))
    np.testing.assert_allclose(shared_actual, shared_expected, atol=1e-4)


def test_absorbed_archived_and_installed_produce_reopenable_configs(tmp_path: pathlib.Path) -> None:
    """Source configs absorb cleanly; .ocioz archives and atomic folder installs reopen and evaluate identically."""
    base = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")

    source_dir = tmp_path / "source"
    source_dir.mkdir()
    src_cfg = PyOpenColorIO.Config()
    src_cfg.setVersion(2, 0)
    ref = PyOpenColorIO.ColorSpace(PyOpenColorIO.REFERENCE_SPACE_SCENE, name="lin_rec709_scene")
    extra = PyOpenColorIO.ColorSpace(PyOpenColorIO.REFERENCE_SPACE_SCENE, name="DoubleRec709", toReference=PyOpenColorIO.MatrixTransform.Scale([2.0, 2.0, 2.0, 1.0]))
    src_cfg.addColorSpace(ref)
    src_cfg.addColorSpace(extra)
    src_cfg.setRole(PyOpenColorIO.ROLE_REFERENCE, "lin_rec709_scene")
    src_file = source_dir / "extra.ocio"
    src_file.write_text(src_cfg.serialize(), encoding="utf-8")

    absorbed = settled(ConfigBuild(sources=(src_file,)).absorbed(base))
    assert absorbed.getColorSpace("DoubleRec709") is not None

    build = ConfigBuild(view_transforms=(_lut_view("PackView", 0.8),), sources=(src_file,))
    archive_path = tmp_path / "pack.ocioz"
    assert settled(build.archived(base, archive_path)) == archive_path
    assert archive_path.is_file()
    from_archive = PyOpenColorIO.Config.CreateFromFile(str(archive_path))
    assert "PackView" in from_archive.getViewTransformNames()
    assert from_archive.getColorSpace("DoubleRec709") is not None

    install_dir = tmp_path / "installed"
    install_dir.mkdir()
    stale = install_dir / "stale.txt"
    stale.write_text("remove me", encoding="utf-8")
    installed_ocio = settled(build.installed(base, install_dir))
    assert installed_ocio == install_dir / "config.ocio"
    assert not stale.exists()
    from_disk = PyOpenColorIO.Config.CreateFromFile(str(installed_ocio))

    probes = np.array([[0.15, 0.35, 0.65]], dtype=np.float32)
    arch_out = settled(converted(from_archive, from_archive.getViewTransform("PackView").getTransform(PyOpenColorIO.VIEWTRANSFORM_DIR_FROM_REFERENCE), probes))
    disk_out = settled(converted(from_disk, from_disk.getViewTransform("PackView").getTransform(PyOpenColorIO.VIEWTRANSFORM_DIR_FROM_REFERENCE), probes))
    np.testing.assert_allclose(arch_out, disk_out, atol=1e-5)
