"""LUT node spacings, tetrahedral lattices, baked and exact LUT file outputs, cube splitting, and ASC CDL reading."""

import pathlib

from expression import NOTHING, Some
import numpy
import PyOpenColorIO
import pytest

from rasm.rasters.color import processors
from rasm.rasters.color.lattices import cube_split, Lattice, Logarithmic, Rational, Shaper, Uniform
from rasm.rasters.color.processors import converted
from rasm.rasters.files.luts import corrections, LutFormat, LutOutput
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------

# --- [LATTICES]


def test_uniform_logarithmic_and_rational_shapers_satisfy_domain_laws(raw_ocio_config: PyOpenColorIO.Config) -> None:
    """Uniform default has no shaper; Logarithmic maps scene zero to 0; Rational encodes x/(x+1) on half floats."""
    assert Uniform().shaper is NOTHING
    assert Uniform(low=-0.5, high=2.0).shaper.is_some()

    log_spacing = Logarithmic(low=-8.0, span=16.0)
    (log_shaper,) = log_spacing.shaper.to_list()
    log_out = settled(converted(raw_ocio_config, log_shaper, numpy.array([[0.0, 0.0, 0.0], [2.0**8 - 2.0**-8, 1.0, 2.0**-8]], dtype=numpy.float32)))
    assert log_out[0, 0] == pytest.approx(0.0, abs=1e-5)
    assert log_out[1, 0] == pytest.approx(1.0, abs=1e-4)

    (rat_shaper,) = Rational().shaper.to_list()
    assert isinstance(rat_shaper, PyOpenColorIO.Lut1DTransform)
    assert rat_shaper.getInputHalfDomain()
    subnormal = float(numpy.finfo(numpy.float16).smallest_subnormal)
    probes = numpy.array([[-5.0, -0.01, 0.0], [subnormal, 1.0, 3.0], [100.0, float(numpy.finfo(numpy.float16).max), numpy.inf]], dtype=numpy.float32)
    rat_out = settled(converted(raw_ocio_config, rat_shaper, probes))
    numpy.testing.assert_allclose(rat_out, [[0, 0, 0], [subnormal / (subnormal + 1), 0.5, 0.75], [100 / 101, 65504 / 65505, 1.0]], atol=1e-4)


@pytest.mark.parametrize("spacing", [Uniform(), Uniform(low=-0.25, high=1.5), Logarithmic(low=-6.0, span=12.0), Rational()], ids=repr)
def test_lattice_samples_and_transform_reproduce_node_values_exactly(spacing: Shaper, raw_ocio_config: PyOpenColorIO.Config) -> None:
    """Sampling a lattice and feeding a linear transform through transform() recovers exact values at every node."""
    lattice = Lattice(size=9, shaper=spacing)
    nodes = settled(lattice.samples())
    assert nodes.shape == (9, 81, 3)

    mix = numpy.array([[0.7, 0.2, 0.1], [0.1, 0.8, 0.1], [0.05, 0.15, 0.8]], dtype=numpy.float32)
    bounded = numpy.where(numpy.isfinite(nodes), numpy.clip(nodes, -10.0, 100.0), 100.0)
    targets = bounded @ mix.T
    group = lattice.transform(targets)
    evaluated = settled(converted(raw_ocio_config, group, bounded))
    finite = numpy.isfinite(nodes).all(axis=-1) & (nodes >= -10.0).all(axis=-1) & (nodes <= 100.0).all(axis=-1)
    assert finite.any()
    numpy.testing.assert_allclose(evaluated[finite], targets[finite], atol=2e-4)

    if spacing == Uniform():
        probes = numpy.array([[0.2, 0.4, 0.7], [0.8, 0.1, 0.3]], dtype=numpy.float32)
        numpy.testing.assert_allclose(settled(converted(raw_ocio_config, group, probes)), probes @ mix.T, atol=1e-5)


def test_cube_split_separates_prefix_from_3d_lut_and_suffix_equivalently(raw_ocio_config: PyOpenColorIO.Config) -> None:
    """cube_split returns NOTHING without a 3D LUT and an equivalent prefix+lattice split with one."""
    probes = numpy.array([[0.2, 0.4, 0.6], [0.7, 0.3, 0.1], [0.5, 0.8, 0.2]], dtype=numpy.float32)

    linear_only = PyOpenColorIO.GroupTransform([processors.matrix(numpy.diag([0.9, 1.1, 0.8]))])
    prefix_only, maybe_cube = settled(cube_split(raw_ocio_config, linear_only))
    assert maybe_cube is NOTHING
    numpy.testing.assert_allclose(settled(converted(raw_ocio_config, prefix_only, probes)), settled(converted(raw_ocio_config, linear_only, probes)), atol=1e-6)

    lattice = Lattice(size=9)
    nodes = settled(lattice.samples())
    curve = numpy.power(numpy.clip(nodes, 0.0, 1.0), 1.2).astype(numpy.float32)
    full = PyOpenColorIO.GroupTransform([
        processors.matrix(numpy.diag([0.8, 0.9, 0.7])),
        lattice.transform(curve),
        processors.matrix(numpy.array([[0.9, 0.1, 0.0], [0.0, 0.95, 0.05], [0.05, 0.0, 0.95]])),
    ])
    prefix, cube_part = settled(cube_split(raw_ocio_config, full))
    ((split_lattice, split_outputs),) = cube_part.to_list()
    rebuilt = PyOpenColorIO.GroupTransform([prefix, split_lattice.transform(split_outputs)])
    numpy.testing.assert_allclose(settled(converted(raw_ocio_config, rebuilt, probes)), settled(converted(raw_ocio_config, full, probes)), atol=1e-4)


# --- [FILES]


def test_lut_output_written_exact_and_baked(tmp_path: pathlib.Path, raw_ocio_config: PyOpenColorIO.Config) -> None:
    """LutOutput writes exact CLF and baked cube files readable back through FileTransform."""
    clf_fmt = LutFormat.clf()
    cube_fmt = next(row for row in LutFormat.bakeable() if row.extension == "cube")
    assert clf_fmt.extension == "clf"

    mat = numpy.array([[0.8, 0.15, 0.05], [0.1, 0.85, 0.05], [0.05, 0.1, 0.85]], dtype=numpy.float64)
    source = PyOpenColorIO.GroupTransform([processors.matrix(mat)])
    probes = numpy.array([[0.1, 0.2, 0.3], [0.8, 0.5, 0.2], [0.4, 0.9, 0.6]], dtype=numpy.float32)
    expected = probes @ mat.T

    for filename, output in (("exact.clf", LutOutput(format=clf_fmt)), ("baked.cube", LutOutput(format=cube_fmt, lattice=Lattice(size=17)))):
        path = tmp_path / filename
        assert settled(output.written({path: source})) == (path,)
        actual = probes.copy()
        raw_ocio_config.getProcessor(PyOpenColorIO.FileTransform(src=str(path))).getDefaultCPUProcessor().applyRGB(actual)
        numpy.testing.assert_allclose(actual, expected, atol=2e-6, rtol=0, err_msg=path.name)

    bad_path = tmp_path / "nope.lut"
    assert len(refused(LutOutput(format=LutFormat(name="nonexistent_format", extension="lut")).written({bad_path: source}), Reason.FAILED)) == 1
    assert not bad_path.exists()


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
    numpy.testing.assert_allclose([transform.getOffset() for _, transform in rows], [[0.01, -0.02, 0.0], [0.0, 0.0, 0.0]], atol=1e-6)
    numpy.testing.assert_allclose([transform.getPower() for _, transform in rows], [[1.1, 1.0, 0.9], [1.0, 1.0, 1.0]], atol=1e-6)
    assert tuple(transform.getSat() for _, transform in rows) == pytest.approx((1.15, 0.8))

    assert len(refused(corrections(tmp_path / "missing.ccc"), Reason.FAILED)) == 1
