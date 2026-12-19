"""LUT node spacings, tetrahedral lattices, baked and exact LUT file outputs, cube splitting, and ASC CDL reading."""

import pathlib

from expression import NOTHING, Some
import numpy
import PyOpenColorIO
import pytest

from rasm.imaging.color import processors
from rasm.imaging.color.luts import corrections, cube_split, Lattice, Logarithmic, LutFormat, LutOutput, pack_lattice, Rational, Shaper, tetrahedral_eval, Uniform, unpack_lattice, write_clf
from rasm.imaging.color.processors import converted
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SPACINGS_AND_LATTICES]


def test_uniform_logarithmic_and_rational_shapers_satisfy_domain_laws() -> None:
    """Uniform default has no shaper; Logarithmic maps scene zero to 0; Rational encodes x/(x+1) on half floats."""
    assert Uniform().shaper is NOTHING
    assert Uniform(low=-0.5, high=2.0).shaper.is_some()

    config = PyOpenColorIO.Config.CreateRaw()
    log_spacing = Logarithmic(low=-8.0, span=16.0)
    (log_shaper,) = log_spacing.shaper.to_list()
    log_out = settled(converted(config, log_shaper, numpy.array([[0.0, 0.0, 0.0], [2.0**8 - 2.0**-8, 1.0, 2.0**-8]], dtype=numpy.float32)))
    assert log_out[0, 0] == pytest.approx(0.0, abs=1e-5)
    assert log_out[1, 0] == pytest.approx(1.0, abs=1e-4)

    (rat_shaper,) = Rational().shaper.to_list()
    assert isinstance(rat_shaper, PyOpenColorIO.Lut1DTransform)
    assert rat_shaper.getInputHalfDomain()
    subnormal = float(numpy.finfo(numpy.float16).smallest_subnormal)
    probes = numpy.array([[-5.0, -0.01, 0.0], [subnormal, 1.0, 3.0], [100.0, float(numpy.finfo(numpy.float16).max), numpy.inf]], dtype=numpy.float32)
    rat_out = settled(converted(config, rat_shaper, probes))
    numpy.testing.assert_allclose(rat_out, [[0, 0, 0], [subnormal / (subnormal + 1), 0.5, 0.75], [100 / 101, 65504 / 65505, 1.0]], atol=1e-4)


@pytest.mark.parametrize("spacing", [Uniform(), Uniform(low=-0.25, high=1.5), Logarithmic(low=-6.0, span=12.0), Rational()])
def test_lattice_samples_and_transform_reproduce_node_values_exactly(spacing: Shaper) -> None:
    """Sampling a lattice and feeding a linear transform through transform() recovers exact values at every node."""
    lattice = Lattice(size=9, shaper=spacing)
    nodes = settled(lattice.samples())
    assert nodes.shape == (9, 81, 3)

    mix = numpy.array([[0.7, 0.2, 0.1], [0.1, 0.8, 0.1], [0.05, 0.15, 0.8]], dtype=numpy.float32)
    bounded = numpy.where(numpy.isfinite(nodes), numpy.clip(nodes, -10.0, 100.0), 100.0)
    targets = bounded @ mix.T
    group = lattice.transform(targets)
    config = PyOpenColorIO.Config.CreateRaw()
    evaluated = settled(converted(config, group, bounded))
    finite = numpy.isfinite(nodes).all(axis=-1) & (nodes >= -10.0).all(axis=-1) & (nodes <= 100.0).all(axis=-1)
    numpy.testing.assert_allclose(evaluated[finite], targets[finite], atol=2e-4)

    if isinstance(spacing, Uniform) and spacing.low == 0.0 and spacing.high == 1.0:
        unpacked = unpack_lattice(targets, lattice.size)
        numpy.testing.assert_array_equal(pack_lattice(unpacked), targets)
        probes = numpy.array([[0.2, 0.4, 0.7], [0.8, 0.1, 0.3]], dtype=numpy.float32)
        numpy.testing.assert_allclose(tetrahedral_eval(targets, probes), probes @ mix.T, atol=1e-5)


# --- [FILES_AND_SPLITTING]


def test_lut_output_written_exact_and_baked(tmp_path: pathlib.Path) -> None:
    """LutOutput writes exact CLF and baked cube files readable back through FileTransform."""
    clf_fmt = LutFormat.clf()
    cube_fmt = next(row for row in LutFormat.bakeable() if row.extension == "cube")
    assert clf_fmt.extension == "clf"

    mat = numpy.array([[0.8, 0.15, 0.05], [0.1, 0.85, 0.05], [0.05, 0.1, 0.85]], dtype=numpy.float64)
    source = PyOpenColorIO.GroupTransform([processors.matrix(mat)])
    probes = numpy.array([[0.1, 0.2, 0.3], [0.8, 0.5, 0.2], [0.4, 0.9, 0.6]], dtype=numpy.float32)
    expected = probes @ mat.T

    clf_path = tmp_path / "exact.clf"
    cube_path = tmp_path / "baked.cube"
    assert settled(write_clf(tmp_path / "direct.clf", source)) == tmp_path / "direct.clf"
    assert settled(LutOutput.clf().written({clf_path: source})) == (clf_path,)
    assert settled(LutOutput(format=cube_fmt, lattice=Some(Lattice(size=17))).written({cube_path: source})) == (cube_path,)

    config = PyOpenColorIO.Config.CreateRaw()
    paths = (clf_path, cube_path)
    actual = numpy.stack([settled(converted(config, PyOpenColorIO.FileTransform(src=str(path)), probes)) for path in paths])
    numpy.testing.assert_allclose(actual, numpy.repeat(expected[None], len(paths), axis=0), atol=2e-3)

    bad_path = tmp_path / "nope.lut"
    assert len(refused(LutOutput(format=LutFormat(name="nonexistent_format", extension="lut")).written({bad_path: source}), Reason.FAILED)) == 1
    assert not bad_path.exists()


def test_cube_split_separates_prefix_from_3d_lut_and_suffix_equivalently() -> None:
    """cube_split returns NOTHING without a 3D LUT and an equivalent prefix+lattice split with one."""
    config = PyOpenColorIO.Config.CreateRaw()
    probes = numpy.array([[0.2, 0.4, 0.6], [0.7, 0.3, 0.1], [0.5, 0.8, 0.2]], dtype=numpy.float32)

    linear_only = PyOpenColorIO.GroupTransform([processors.matrix(numpy.diag([0.9, 1.1, 0.8]))])
    prefix_only, maybe_cube = settled(cube_split(config, linear_only))
    assert maybe_cube is NOTHING
    numpy.testing.assert_allclose(settled(converted(config, prefix_only, probes)), settled(converted(config, linear_only, probes)), atol=1e-6)

    lattice = Lattice(size=9)
    nodes = settled(lattice.samples())
    curve = numpy.power(numpy.clip(nodes, 0.0, 1.0), 1.2).astype(numpy.float32)
    full = PyOpenColorIO.GroupTransform([
        processors.matrix(numpy.diag([0.8, 0.9, 0.7])),
        lattice.transform(curve),
        processors.matrix(numpy.array([[0.9, 0.1, 0.0], [0.0, 0.95, 0.05], [0.05, 0.0, 0.95]])),
    ])
    prefix, cube_part = settled(cube_split(config, full))
    (split_lattice, split_outputs) = cube_part.to_list()[0]
    rebuilt = PyOpenColorIO.GroupTransform([prefix, split_lattice.transform(split_outputs)])
    numpy.testing.assert_allclose(settled(converted(config, rebuilt, probes)), settled(converted(config, full, probes)), atol=1e-4)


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
    assert tuple(identifier for identifier, _ in rows) == (Some("shot_a"), NOTHING)
    numpy.testing.assert_allclose([transform.getSlope() for _, transform in rows], [[1.2, 1.0, 0.8], [0.9, 0.9, 0.9]], atol=1e-6)
    assert tuple(transform.getSat() for _, transform in rows) == pytest.approx((1.15, 0.8))

    assert len(refused(corrections(tmp_path / "missing.ccc"), Reason.FAILED)) == 1
