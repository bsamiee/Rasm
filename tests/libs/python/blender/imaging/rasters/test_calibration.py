"""Published color charts, chart sampling in perspective, and the matrix between two cameras."""

from expression import NOTHING
import numpy
import PyOpenColorIO
import pytest

from rasm.rasters.color.calibration import Calibration
from rasm.rasters.color.charts import ChartPlacement, Clipped, Finding, PublishedChart, Reversed, Skewed
from rasm.rasters.color.processors import converted, REC709_SCENE
from rasm.rasters.errors import RasterReason
from rasm.rasters.frames import Quad
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------

# --- [CHARTS]


@pytest.mark.parametrize("chart", list(PublishedChart))
def test_the_middle_gray_of_a_chart_stays_gray_at_its_published_lightness(ocio_config: PyOpenColorIO.Config, chart: PublishedChart) -> None:
    """Both makers print it at L* 51 under D50, 19% of the light, which adaptation to the white of the space leaves neutral."""
    patches = settled(chart.values(ocio_config, REC709_SCENE))
    numpy.testing.assert_allclose(patches[chart.neutral], 0.19, atol=0.004)


@pytest.mark.parametrize(
    "corners, found",
    [
        (((0.2, 0.8), (0.8, 0.8), (0.8, 0.2), (0.2, 0.2)), ()),
        (((0.2, 0.2), (0.8, 0.2), (0.8, 0.8), (0.2, 0.8)), (Reversed,)),
        (((0.45, 0.6), (0.55, 0.6), (0.95, 0.2), (0.05, 0.2)), (Skewed,)),
        (((-0.2, 0.8), (0.8, 0.8), (0.8, 0.2), (-0.2, 0.2)), (Clipped,)),
    ],
    ids=("square", "upside-down", "oblique", "past-the-edge"),
)
def test_a_placement_tells_what_spoils_its_samples(corners: tuple[tuple[float, float], tuple[float, float], tuple[float, float], tuple[float, float]], found: tuple[type[Finding], ...]) -> None:
    """A chart upside down, seen too obliquely or cut by the frame still samples 24 colors, so the placement has to say it."""
    (findings,) = settled(ChartPlacement(quad=Quad(corners=corners)).findings(1.0)).to_list()
    assert tuple(map(type, findings)) == found


def test_a_chart_in_perspective_gives_back_the_colors_of_its_patches() -> None:
    """Sample a projected chart at its known patch locations."""
    patch = numpy.arange(24, dtype=numpy.float32)
    truth = numpy.column_stack((patch / 32, (23 - patch) / 32, (7 * patch % 24) / 32))
    camera = numpy.array([[0.62, 0.045, 0.14], [-0.04, 0.525, 0.18], [0.12, -0.10, 1.0]])
    corners = numpy.array(((0, 1, 1), (1, 1, 1), (1, 0, 1), (0, 0, 1))) @ camera.T

    height, width = 240, 320
    s, t = numpy.meshgrid((numpy.arange(width) + 0.5) / width, 1.0 - (numpy.arange(height) + 0.5) / height)
    coordinates = numpy.stack((s, t, numpy.ones_like(s)), axis=-1) @ numpy.linalg.inv(camera).T
    uv = coordinates[..., :2] / coordinates[..., 2:]
    inside = ((uv >= 0.0) & (uv < 1.0)).all(axis=-1)
    col, row = numpy.floor(uv[inside] * [6, -4] + [0, 4]).astype(numpy.intp).clip(0, [5, 3]).T
    plane = numpy.zeros((height, width, 4), dtype=numpy.float32)
    plane[inside] = numpy.column_stack((truth[6 * row + col], numpy.ones(len(row))))

    ((_, measured),) = settled(ChartPlacement(quad=Quad.of(corners / corners[:, 2:]), footprint=0.5).means(plane)).to_list()
    numpy.testing.assert_allclose(measured, truth, atol=2e-3)


# --- [CALIBRATION]


def test_a_fit_recovers_the_matrix_between_two_cameras_and_refuses_patches_that_span_none(ocio_config: PyOpenColorIO.Config) -> None:
    """The matrix acts on RGB columns in OpenColorIO too, and a neutral four times as bright is two stops of exposure."""
    reference = numpy.array(settled(PublishedChart.COLORCHECKER_CLASSIC.values(ocio_config, REC709_SCENE)), dtype=numpy.float64)
    truth = numpy.array([[1.15, -0.08, 0.03], [0.05, 0.92, 0.04], [-0.02, 0.07, 1.08]], dtype=numpy.float64)
    measured = reference @ numpy.linalg.inv(truth).T
    fit = settled(Calibration.fit(tuple((tuple(m.tolist()), tuple(r.tolist())) for m, r in zip(measured, reference))))
    numpy.testing.assert_allclose(fit.color_matrix, truth, atol=1e-9)
    numpy.testing.assert_allclose(settled(converted(ocio_config, fit.transform, measured.astype(numpy.float32))), reference, atol=1e-5)

    (exposed,) = settled(fit.normalized((0.2, 0.2, 0.2), (0.8, 0.8, 0.8), ocio_config)).to_list()
    assert exposed.exposure == pytest.approx(2.0, abs=1e-12)
    numpy.testing.assert_allclose(exposed.matrix, truth / 4.0, atol=1e-9)
    assert settled(fit.normalized((0.0, 0.0, 0.0), (0.5, 0.5, 0.5), ocio_config)) is NOTHING

    flat = (((1.0, 0.0, 0.0), (0.5, 0.5, 0.5)), ((0.0, 1.0, 0.0), (0.5, 0.5, 0.5)), ((0.0, 0.0, 1.0), (0.5, 0.5, 0.5)))
    refused(Calibration.fit(flat), RasterReason.RANK_DEFICIENT)
