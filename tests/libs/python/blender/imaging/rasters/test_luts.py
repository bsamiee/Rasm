"""Tables and grades as files other programs read, and the lattices behind them."""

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


@pytest.mark.parametrize("spacing", [Uniform(), Uniform(low=-0.25, high=1.5), Logarithmic(low=-6.0, span=12.0), Rational()])
def test_a_table_gives_back_what_was_sampled_at_its_nodes(spacing: Shaper) -> None:
    """The shaper undoes the spacing of the nodes, and channels and axes keep their order."""
    lattice = Lattice(size=9, shaper=spacing)
    nodes = settled(lattice.samples())
    held = ((nodes >= -10.0) & (nodes <= 100.0)).all(axis=-1)
    inputs = numpy.clip(nodes, -10.0, 100.0)
    outputs = inputs @ numpy.array([[0.7, 0.2, 0.1], [0.1, 0.8, 0.1], [0.05, 0.15, 0.8]], dtype=numpy.float32).T
    read = settled(converted(PyOpenColorIO.Config.CreateRaw(), lattice.transform(outputs), inputs))
    numpy.testing.assert_allclose(read[held], outputs[held], atol=2e-4)


def test_a_grade_parts_into_what_comes_before_its_cube_and_the_cube() -> None:
    """Blender's compositor runs both in turn, and a grade without a table has no cube."""
    config = PyOpenColorIO.Config.CreateRaw()
    probes = numpy.array([[0.2, 0.4, 0.6], [0.7, 0.3, 0.1], [0.5, 0.8, 0.2]], dtype=numpy.float32)
    lattice, gain = Lattice(size=9), processors.matrix(numpy.diag([0.8, 0.9, 0.7]))
    curved = lattice.transform(numpy.power(settled(lattice.samples()), 1.2).astype(numpy.float32))
    grade = PyOpenColorIO.GroupTransform([gain, curved, processors.matrix(numpy.array([[0.9, 0.1, 0.0], [0.0, 0.95, 0.05], [0.05, 0.0, 0.95]]))])
    prefix, cube = settled(cube_split(config, grade))
    ((split, outputs),) = cube.to_list()
    rebuilt = PyOpenColorIO.GroupTransform([prefix, split.transform(outputs)])
    numpy.testing.assert_allclose(settled(converted(config, rebuilt, probes)), settled(converted(config, grade, probes)), atol=1e-4)
    assert settled(cube_split(config, gain))[1] is NOTHING


# --- [FILES]


def test_an_exact_and_a_baked_file_give_the_grade_they_were_written_from(tmp_path: pathlib.Path) -> None:
    """OpenColorIO reads both back, and a format it cannot write leaves no file."""
    weights = numpy.array([[0.8, 0.15, 0.05], [0.1, 0.85, 0.05], [0.05, 0.1, 0.85]])
    grade = PyOpenColorIO.GroupTransform([processors.matrix(weights)])
    probes = numpy.array([[0.1, 0.2, 0.3], [0.8, 0.5, 0.2], [0.4, 0.9, 0.6]], dtype=numpy.float32)
    cube = LutOutput(format=next(row for row in LutFormat.bakeable() if row.extension == "cube"), lattice=Some(Lattice(size=17)))
    for path, output in ((tmp_path / "exact.clf", LutOutput.clf()), (tmp_path / "baked.cube", cube)):
        settled(output.written({path: grade}))
        read = probes.copy()
        PyOpenColorIO.Config.CreateRaw().getProcessor(PyOpenColorIO.FileTransform(src=str(path))).getDefaultCPUProcessor().applyRGB(read)
        numpy.testing.assert_allclose(read, probes @ weights.T, atol=2e-6, rtol=0, err_msg=path.name)

    path = tmp_path / "nope.lut"
    refused(LutOutput(format=LutFormat(name="nonexistent_format", extension="lut")).written({path: grade}), Reason.FAILED)
    assert not path.exists()


def test_a_collection_of_asc_corrections_keeps_its_order_and_names(tmp_path: pathlib.Path) -> None:
    """ASC CDL 1.2 lets a correction leave its id out, and a file nobody wrote is refused."""
    path = tmp_path / "grades.ccc"
    path.write_text(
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
    rows = settled(corrections(path))
    assert [identifier for identifier, _ in rows] == [Some("shot_a"), NOTHING]
    numpy.testing.assert_allclose([transform.getSlope() for _, transform in rows], [[1.2, 1.0, 0.8], [0.9, 0.9, 0.9]], atol=1e-6)
    refused(corrections(tmp_path / "missing.ccc"), Reason.FAILED)
