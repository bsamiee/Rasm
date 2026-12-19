"""Published color charts, perspective chart sampling, diagnostic findings, and Cheung 2004 calibration fits."""

import math

from expression import NOTHING
import numpy
import PyOpenColorIO
import pytest

from rasm.imaging.color.calibration import Calibration, ChartPlacement, Clipped, converted_colors, PolynomialCalibration, PublishedChart, Reversed, Skewed, Wide
from rasm.imaging.color.processors import converted, REC709_SCENE, WorkingSpace
from rasm.imaging.errors import ImagingReason
from rasm.imaging.geometry.frames import Homography, Quad
from rasm.imaging.geometry.panoramas import Equirectangular, PanoramaView, Rectilinear
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CHARTS]


@pytest.mark.parametrize("chart", list(PublishedChart))
def test_published_charts_provide_24_positive_patches_with_monotonic_gray_ramp(ocio_config: PyOpenColorIO.Config, chart: PublishedChart) -> None:
    """ColorChecker Classic and SpyderCheckr 24 have 6x4 grids, neutral index 21, and monotonic gray ramps."""
    assert (tuple(chart.shape), chart.neutral) == ((6, 4), 21)
    rgb = numpy.array(settled(chart.values(ocio_config, REC709_SCENE)), dtype=numpy.float64)
    assert rgb.shape == (24, 3)
    assert numpy.isfinite(rgb).all()
    grays = rgb[18:24].mean(axis=1)
    assert numpy.all(numpy.diff(grays) < 0.0)
    assert 0.15 <= grays[3] <= 0.22


# --- [PLACEMENT_AND_FINDINGS]


def test_chart_placement_findings_detect_reversed_skewed_wide_and_clipped_geometries() -> None:
    """Clean placement has zero findings; each defect triggers its exact typed Finding variant."""
    clean = ChartPlacement(quad=Quad(corners=((0.2, 0.8), (0.8, 0.8), (0.8, 0.2), (0.2, 0.2))))
    assert settled(clean.findings(1.0)).to_list() == [()]

    cases = (
        (((0.2, 0.2), (0.8, 0.2), (0.8, 0.8), (0.2, 0.8)), lambda item: isinstance(item, Reversed) and item.area > 0.0),
        (((0.45, 0.6), (0.55, 0.6), (0.95, 0.2), (0.05, 0.2)), lambda item: isinstance(item, Skewed) and (item.narrowest < math.radians(60.0) or item.widest > math.radians(120.0))),
        (((-0.2, 0.8), (0.8, 0.8), (0.8, 0.2), (-0.2, 0.2)), lambda item: isinstance(item, Clipped) and bool(item.patches)),
    )
    missing = [corners for corners, predicate in cases for rows in (settled(ChartPlacement(quad=Quad(corners=corners)).findings(1.0)).to_list(),) if len(rows) != 1 or not any(map(predicate, rows[0]))]
    assert not missing

    wide_view = PanoramaView(source=Equirectangular(), view=Rectilinear(aspect=1.5, field_of_view=math.radians(135.0)))
    pano_quad = Quad.of(wide_view.to_panorama(clean.quad.samples))
    (wide_findings,) = settled(ChartPlacement(quad=pano_quad, panorama=wide_view).findings(1.5)).to_list()
    assert any(isinstance(item, Wide) and item.field_of_view > math.radians(120.0) for item in wide_findings)

    concave = Quad(corners=((0.0, 1.0), (1.0, 1.0), (0.3, 0.7), (0.0, 0.0)))
    assert settled(ChartPlacement(quad=concave).findings(1.0)) is NOTHING


def test_chart_placement_means_recovers_exact_patch_colors_from_perspective_warped_chart(ocio_config: PyOpenColorIO.Config) -> None:
    """Synthetic perspective-warped 24-patch chart recovers every patch RGB mean accurately."""
    truth = numpy.array(settled(PublishedChart.COLORCHECKER_CLASSIC.values(ocio_config, REC709_SCENE)), dtype=numpy.float32)
    quad = Quad(corners=((0.18, 0.86), (0.82, 0.80), (0.90, 0.18), (0.12, 0.24)))
    (homography,) = settled(Homography.of(quad)).to_list()

    height, width = 240, 320
    s = (numpy.arange(width, dtype=numpy.float64) + 0.5) / width
    t = 1.0 - (numpy.arange(height, dtype=numpy.float64) + 0.5) / height
    uv = homography.to_plane(numpy.stack((*numpy.meshgrid(s, t), numpy.ones((height, width))), axis=-1))
    inside = (uv[..., 2] > 0.0) & numpy.all((uv[..., :2] >= 0.0) & (uv[..., :2] < 1.0), axis=-1)
    col, row = numpy.moveaxis(numpy.floor(uv[..., :2] * [6, -4] + [0, 4]).astype(numpy.intp), -1, 0)
    plane = numpy.zeros((height, width, 4), dtype=numpy.float32)
    plane[inside] = numpy.column_stack((truth[6 * numpy.clip(row[inside], 0, 3) + col[inside]], numpy.ones(numpy.count_nonzero(inside))))

    placement = ChartPlacement(chart=PublishedChart.COLORCHECKER_CLASSIC, quad=quad, footprint=0.5)
    (_, measured) = settled(placement.means(plane)).to_list()[0]
    numpy.testing.assert_allclose(measured, truth, atol=2e-3)

    pano_quad = Quad(corners=((0.42, 0.62), (0.58, 0.60), (0.59, 0.44), (0.43, 0.45)))
    (framed,) = ChartPlacement(quad=pano_quad).framed(0.75).to_list()
    (viewed,) = framed.viewed.to_list()
    realigned = framed.realigned(viewed)
    numpy.testing.assert_allclose(realigned.quad.samples, pano_quad.samples, atol=1e-10)


# --- [CALIBRATION]


def test_calibration_fit_recovers_exact_matrix_inverts_normalizes_and_refuses_singular_or_ill_conditioned(ocio_config: PyOpenColorIO.Config) -> None:
    """Cheung 2004 recovers known 3x3 color matrices, inverts and factors exposure, and refuses degenerate fits."""
    reference = numpy.array(settled(PublishedChart.COLORCHECKER_CLASSIC.values(ocio_config, REC709_SCENE)), dtype=numpy.float64)
    truth = numpy.array([[1.15, -0.08, 0.03], [0.05, 0.92, 0.04], [-0.02, 0.07, 1.08]], dtype=numpy.float64)
    measured = reference @ numpy.linalg.inv(truth).T
    pairs = tuple((tuple(m.tolist()), tuple(r.tolist())) for m, r in zip(measured, reference))

    fit = settled(Calibration.fit(pairs))
    numpy.testing.assert_allclose(fit.color_matrix, truth, atol=1e-9)
    report = settled(fit.evaluate(pairs, ocio_config, WorkingSpace(name="Linear Rec.709 (sRGB)", interop_id="lin_rec709_scene")))
    assert report.max_delta_e == pytest.approx(0.0, abs=1e-7)
    poly14 = settled(PolynomialCalibration.fit(pairs, terms=14))
    poly_report = settled(poly14.evaluate(pairs, ocio_config, WorkingSpace(name="Linear Rec.709 (sRGB)", interop_id="lin_rec709_scene")))
    assert poly_report.terms == 14
    assert poly_report.max_delta_e == pytest.approx(0.0, abs=1e-6)
    numpy.testing.assert_allclose(numpy.array(fit.inverted.color_matrix) @ numpy.array(fit.color_matrix), numpy.eye(3), atol=1e-11)
    assert fit.inverted.exposure == -fit.exposure

    numpy.testing.assert_allclose(settled(converted(ocio_config, fit.transform, measured.astype(numpy.float32))), reference, atol=1e-5)

    (norm,) = settled(fit.normalized((0.2, 0.2, 0.2), (0.8, 0.8, 0.8), ocio_config)).to_list()
    assert norm.exposure == pytest.approx(2.0, abs=1e-12)
    numpy.testing.assert_allclose(norm.matrix, numpy.array(fit.color_matrix) * 0.25, atol=1e-12)
    assert settled(fit.normalized((0.0, 0.0, 0.0), (0.5, 0.5, 0.5), ocio_config)) is NOTHING

    degenerate = (((1.0, 0.0, 0.0), (0.5, 0.5, 0.5)), ((0.0, 1.0, 0.0), (0.5, 0.5, 0.5)), ((0.0, 0.0, 1.0), (0.5, 0.5, 0.5)))
    assert len(refused(Calibration.fit(degenerate), ImagingReason.RANK_DEFICIENT)) == 1

    with pytest.raises(ValueError, match=r"\("):
        Calibration(color_matrix=((1.0, 0.0, 0.0), (0.0, 1.0, 0.0), (0.0, 0.0, 1e-18)))


def test_converted_colors_matches_ocio_and_refuses_overflow(ocio_config: PyOpenColorIO.Config) -> None:
    """converted_colors transforms finite rows accurately and refuses float32 overflow."""
    rows = ((0.5, 0.25, 0.125), (0.18, 0.18, 0.18))
    converted_rows = settled(converted_colors(ocio_config, REC709_SCENE, "ACEScg", rows))
    expected = numpy.array(rows, dtype=numpy.float32)
    ocio_config.getProcessor(REC709_SCENE, "ACEScg").getDefaultCPUProcessor().applyRGB(expected)
    numpy.testing.assert_allclose(converted_rows, expected, atol=1e-6)

    assert len(refused(converted_colors(ocio_config, REC709_SCENE, "ACEScg", ((1e300, 0.0, 0.0),)), Reason.FAILED)) == 1
