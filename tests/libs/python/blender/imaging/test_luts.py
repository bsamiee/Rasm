"""LUT node spacings, tetrahedral lattices, baked and exact LUT file outputs, cube splitting, and ASC CDL reading."""

import pathlib

from expression import Error, NOTHING, Some
import numpy as np
import PyOpenColorIO
import pytest

from rasm_imaging import converted, corrections, cube_split, Lattice, LATTICE_SIZES, Logarithmic, LutFormat, LutOutput, processors, Rational, Spacing, Uniform
from rasm_records import Fault, Reason
from rasm_testing import settled

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SPACINGS_AND_LATTICES]


def test_uniform_logarithmic_and_rational_shapers_satisfy_domain_laws() -> None:
    """Uniform default has no shaper; Logarithmic maps scene zero to 0; Rational encodes x/(x+1) on half floats."""
    assert Uniform().shaper is NOTHING
    assert Uniform(low=-0.5, high=2.0).shaper.is_some()

    config = PyOpenColorIO.Config.CreateRaw()
    log_spacing = Logarithmic(low=-8.0, span=16.0)
    (log_shaper,) = log_spacing.shaper.to_list()
    log_out = settled(converted(config, log_shaper, np.array([[0.0, 0.0, 0.0], [2.0**8 - 2.0**-8, 1.0, 2.0**-8]], dtype=np.float32)))
    assert log_out[0, 0] == pytest.approx(0.0, abs=1e-5)
    assert log_out[1, 0] == pytest.approx(1.0, abs=1e-4)

    (rat_shaper,) = Rational().shaper.to_list()
    assert isinstance(rat_shaper, PyOpenColorIO.Lut1DTransform)
    assert rat_shaper.getInputHalfDomain()
    subnormal = float(np.finfo(np.float16).smallest_subnormal)
    probes = np.array([[-5.0, -0.01, 0.0], [subnormal, 1.0, 3.0], [100.0, float(np.finfo(np.float16).max), np.inf]], dtype=np.float32)
    rat_out = settled(converted(config, rat_shaper, probes))
    np.testing.assert_allclose(rat_out[0], [0.0, 0.0, 0.0], atol=1e-6)
    np.testing.assert_allclose(rat_out[1], [subnormal / (subnormal + 1.0), 0.5, 0.75], atol=1e-4)
    np.testing.assert_allclose(rat_out[2], [100.0 / 101.0, 65504.0 / 65505.0, 1.0], atol=1e-4)


@pytest.mark.parametrize("spacing", [Uniform(), Uniform(low=-0.25, high=1.5), Logarithmic(low=-6.0, span=12.0), Rational()])
def test_lattice_samples_and_transform_reproduce_node_values_exactly(spacing: Spacing) -> None:
    """Sampling a lattice and feeding a linear transform through transform() recovers exact values at every node."""
    assert 33 in LATTICE_SIZES
    lattice = Lattice(size=9, spacing=spacing)
    nodes = settled(lattice.samples())
    assert nodes.shape == (9, 81, 3)

    mix = np.array([[0.7, 0.2, 0.1], [0.1, 0.8, 0.1], [0.05, 0.15, 0.8]], dtype=np.float32)
    bounded = np.where(np.isfinite(nodes), np.clip(nodes, -10.0, 100.0), 100.0)
    targets = bounded @ mix.T
    group = lattice.transform(targets)
    config = PyOpenColorIO.Config.CreateRaw()
    evaluated = settled(converted(config, group, bounded))
    finite = np.isfinite(nodes).all(axis=-1) & (nodes >= -10.0).all(axis=-1) & (nodes <= 100.0).all(axis=-1)
    np.testing.assert_allclose(evaluated[finite], targets[finite], atol=2e-4)


# --- [FILES_AND_SPLITTING]


def test_lut_format_listings_and_lut_output_written_exact_and_baked(tmp_path: pathlib.Path) -> None:
    """LutOutput writes exact CLF and baked cube files readable back through FileTransform."""
    suffixes = LutFormat.readable_suffixes()
    assert len(suffixes) == len(set(suffixes))
    assert all(suffix.startswith(".") for suffix in suffixes)

    clf_fmt = next(row for row in LutFormat.writable() if row.extension == "clf")
    cube_fmt = next(row for row in LutFormat.bakeable() if row.extension == "cube")

    mat = np.array([[0.8, 0.15, 0.05], [0.1, 0.85, 0.05], [0.05, 0.1, 0.85]], dtype=np.float64)
    source = PyOpenColorIO.GroupTransform([processors.matrix(mat)])
    probes = np.array([[0.1, 0.2, 0.3], [0.8, 0.5, 0.2], [0.4, 0.9, 0.6]], dtype=np.float32)
    expected = probes @ mat.T

    clf_path = tmp_path / "exact.clf"
    cube_path = tmp_path / "baked.cube"
    assert settled(LutOutput(format=clf_fmt).written({clf_path: source})) == (clf_path,)
    assert settled(LutOutput(format=cube_fmt, lattice=Some(Lattice(size=17, spacing=Uniform()))).written({cube_path: source})) == (cube_path,)

    config = PyOpenColorIO.Config.CreateRaw()
    for path in (clf_path, cube_path):
        loaded = settled(converted(config, PyOpenColorIO.FileTransform(src=str(path)), probes))
        np.testing.assert_allclose(loaded, expected, atol=2e-3)

    bad_path = tmp_path / "nope.lut"
    match LutOutput(format=LutFormat(name="nonexistent_format", extension="lut")).written({bad_path: source}):
        case Error((Fault(reason=Reason.FAILED),)):
            pass
        case other:
            pytest.fail(f"Expected FAILED fault for unknown LUT format, got {other!r}")
    assert not bad_path.exists()


def test_cube_split_separates_prefix_from_3d_lut_and_suffix_equivalently() -> None:
    """cube_split returns NOTHING without a 3D LUT and an equivalent prefix+lattice split with one."""
    config = PyOpenColorIO.Config.CreateRaw()
    probes = np.array([[0.2, 0.4, 0.6], [0.7, 0.3, 0.1], [0.5, 0.8, 0.2]], dtype=np.float32)

    linear_only = PyOpenColorIO.GroupTransform([processors.matrix(np.diag([0.9, 1.1, 0.8]))])
    prefix_only, maybe_cube = settled(cube_split(config, linear_only))
    assert maybe_cube is NOTHING
    np.testing.assert_allclose(settled(converted(config, prefix_only, probes)), settled(converted(config, linear_only, probes)), atol=1e-6)

    lattice = Lattice(size=9, spacing=Uniform())
    nodes = settled(lattice.samples())
    curve = np.power(np.clip(nodes, 0.0, 1.0), 1.2).astype(np.float32)
    full = PyOpenColorIO.GroupTransform([
        processors.matrix(np.diag([0.8, 0.9, 0.7])),
        lattice.transform(curve),
        processors.matrix(np.array([[0.9, 0.1, 0.0], [0.0, 0.95, 0.05], [0.05, 0.0, 0.95]])),
    ])
    prefix, cube_part = settled(cube_split(config, full))
    (split_lattice, split_outputs) = cube_part.to_list()[0]
    rebuilt = PyOpenColorIO.GroupTransform([prefix, split_lattice.transform(split_outputs)])
    np.testing.assert_allclose(settled(converted(config, rebuilt, probes)), settled(converted(config, full, probes)), atol=1e-4)


def test_corrections_reads_ccc_cdl_entries_with_optional_ids_and_refuses_bad_files(tmp_path: pathlib.Path) -> None:
    """ASC CCC files decode every correction in file order with Some(id) or NOTHING, refusing invalid files."""
    ccc = tmp_path / "grades.ccc"
    ccc.write_text(
        """<ColorCorrectionCollection xmlns="urn:ASC:CDL:v1.01">
            <ColorCorrection id="shot_a">
                <SOPNode><Slope>1.2 1.0 0.8</Slope><Offset>0.01 -0.02 0.0</Offset><Power>1.1 1.0 0.9</Power></SOPNode>
                <SatNode><Saturation>1.15</Saturation></SatNode>
            </ColorCorrection>
            <ColorCorrection>
                <SOPNode><Slope>0.9 0.9 0.9</Slope><Offset>0.0 0.0 0.0</Offset><Power>1.0 1.0 1.0</Power></SOPNode>
                <SatNode><Saturation>0.8</Saturation></SatNode>
            </ColorCorrection>
        </ColorCorrectionCollection>""",
        encoding="utf-8",
    )
    rows = settled(corrections(ccc))
    assert len(rows) == 2
    assert rows[0][0] == Some("shot_a")
    assert rows[1][0] is NOTHING
    np.testing.assert_allclose(rows[0][1].getSlope(), [1.2, 1.0, 0.8], atol=1e-6)
    assert rows[0][1].getSat() == pytest.approx(1.15)
    assert rows[1][1].getSat() == pytest.approx(0.8)

    match corrections(tmp_path / "missing.ccc"):
        case Error((Fault(reason=Reason.FAILED),)):
            pass
        case other:
            pytest.fail(f"Expected FAILED fault for missing CDL file, got {other!r}")
