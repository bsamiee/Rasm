"""Published color charts, perspective chart sampling, diagnostic findings, and Cheung 2004 calibration fits."""

import math

from expression import Error, NOTHING
import numpy as np
import PyOpenColorIO
import pytest

from rasm_imaging import (
    Calibration,
    ChartPlacement,
    Clipped,
    converted,
    converted_colors,
    Equirectangular,
    Homography,
    PanoramaView,
    PublishedChart,
    Quad,
    REC709_SCENE,
    Rectilinear,
    Reversed,
    Skewed,
    Wide,
)
from rasm_records import Fault, Reason
from rasm_testing import settled

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CHARTS]


@pytest.mark.parametrize("chart", list(PublishedChart))
def test_published_charts_provide_24_positive_patches_with_monotonic_gray_ramp(chart: PublishedChart) -> None:
    """ColorChecker Classic and SpyderCheckr 24 have 6x4 grids, neutral index 21, and monotonic gray ramps."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    np.testing.assert_array_equal(chart.shape, [6, 4])
    assert chart.neutral == 21
    rgb = np.array(settled(chart.values(config, REC709_SCENE)), dtype=np.float64)
    assert rgb.shape == (24, 3)
    assert np.all(np.isfinite(rgb))
    grays = rgb[18:24].mean(axis=1)
    assert np.all(np.diff(grays) < 0.0)
    assert 0.15 <= grays[3] <= 0.22


# --- [PLACEMENT_AND_FINDINGS]


def test_chart_placement_findings_detect_reversed_skewed_wide_and_clipped_geometries() -> None:
    """Clean placement has zero findings; each defect triggers its exact typed Finding variant."""
    clean = ChartPlacement(quad=Quad(corners=((0.2, 0.8), (0.8, 0.8), (0.8, 0.2), (0.2, 0.2))))
    assert settled(clean.findings(1.0)).to_list() == [()]

    reversed_quad = Quad(corners=((0.2, 0.2), (0.8, 0.2), (0.8, 0.8), (0.2, 0.8)))
    (rev_findings,) = settled(ChartPlacement(quad=reversed_quad).findings(1.0)).to_list()
    assert any(isinstance(item, Reversed) and item.area > 0.0 for item in rev_findings)

    skewed_quad = Quad(corners=((0.45, 0.6), (0.55, 0.6), (0.95, 0.2), (0.05, 0.2)))
    (skew_findings,) = settled(ChartPlacement(quad=skewed_quad).findings(1.0)).to_list()
    assert any(isinstance(item, Skewed) and (item.narrowest < math.radians(60.0) or item.widest > math.radians(120.0)) for item in skew_findings)

    clipped_quad = Quad(corners=((-0.2, 0.8), (0.8, 0.8), (0.8, 0.2), (-0.2, 0.2)))
    (clip_findings,) = settled(ChartPlacement(quad=clipped_quad).findings(1.0)).to_list()
    assert any(isinstance(item, Clipped) and len(item.patches) > 0 for item in clip_findings)

    wide_view = PanoramaView(source=Equirectangular(), view=Rectilinear(aspect=1.5, field_of_view=math.radians(135.0)))
    pano_quad = Quad.of(wide_view.to_panorama(clean.quad.samples))
    (wide_findings,) = settled(ChartPlacement(quad=pano_quad, panorama=wide_view).findings(1.5)).to_list()
    assert any(isinstance(item, Wide) and item.field_of_view > math.radians(120.0) for item in wide_findings)

    concave = Quad(corners=((0.0, 1.0), (1.0, 1.0), (0.3, 0.7), (0.0, 0.0)))
    assert settled(ChartPlacement(quad=concave).findings(1.0)) is NOTHING


def test_chart_placement_means_recovers_exact_patch_colors_from_perspective_warped_chart() -> None:
    """Synthetic perspective-warped 24-patch chart recovers every patch RGB mean accurately."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    truth = np.array(settled(PublishedChart.COLORCHECKER_CLASSIC.values(config, REC709_SCENE)), dtype=np.float32)
    quad = Quad(corners=((0.18, 0.86), (0.82, 0.80), (0.90, 0.18), (0.12, 0.24)))
    (homography,) = settled(Homography.of(quad)).to_list()

    height, width = 240, 320
    s = (np.arange(width, dtype=np.float64) + 0.5) / width
    t = 1.0 - (np.arange(height, dtype=np.float64) + 0.5) / height
    grid_s, grid_t = np.meshgrid(s, t)
    uv = homography.to_plane(np.stack((grid_s, grid_t, np.ones_like(grid_s)), axis=-1))
    inside = (uv[..., 2] > 0.0) & (uv[..., 0] >= 0.0) & (uv[..., 0] < 1.0) & (uv[..., 1] >= 0.0) & (uv[..., 1] < 1.0)
    col = np.clip(np.floor(uv[..., 0] * 6).astype(np.intp), 0, 5)
    row = np.clip(np.floor((1.0 - uv[..., 1]) * 4).astype(np.intp), 0, 3)
    plane = np.zeros((height, width, 4), dtype=np.float32)
    plane[inside, :3] = truth[row[inside] * 6 + col[inside]]
    plane[inside, 3] = 1.0

    placement = ChartPlacement(chart=PublishedChart.COLORCHECKER_CLASSIC, quad=quad, footprint=0.5)
    (_, measured) = settled(placement.means(plane)).to_list()[0]
    np.testing.assert_allclose(measured, truth, atol=2e-3)

    pano_quad = Quad(corners=((0.42, 0.62), (0.58, 0.60), (0.59, 0.44), (0.43, 0.45)))
    (framed,) = ChartPlacement(quad=pano_quad).framed(0.75).to_list()
    (viewed,) = framed.viewed.to_list()
    realigned = framed.realigned(viewed)
    np.testing.assert_allclose(realigned.quad.samples, pano_quad.samples, atol=1e-10)


# --- [CALIBRATION]


def test_calibration_fit_recovers_exact_matrix_inverts_normalizes_and_refuses_singular_or_ill_conditioned() -> None:
    """Cheung 2004 recovers known 3x3 color matrices, inverts and factors exposure, and refuses degenerate fits."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    reference = np.array(settled(PublishedChart.COLORCHECKER_CLASSIC.values(config, REC709_SCENE)), dtype=np.float64)
    truth = np.array([[1.15, -0.08, 0.03], [0.05, 0.92, 0.04], [-0.02, 0.07, 1.08]], dtype=np.float64)
    measured = reference @ np.linalg.inv(truth).T
    pairs = tuple((tuple(m.tolist()), tuple(r.tolist())) for m, r in zip(measured, reference))

    fit = settled(Calibration.fit(pairs))
    np.testing.assert_allclose(fit.color_matrix, truth, atol=1e-9)
    np.testing.assert_allclose(np.array(fit.inverted.color_matrix) @ np.array(fit.color_matrix), np.eye(3), atol=1e-11)
    assert fit.inverted.exposure == -fit.exposure

    oc_out = settled(converted(config, fit.transform, measured.astype(np.float32)))
    np.testing.assert_allclose(oc_out, reference, atol=1e-5)

    (norm,) = settled(fit.normalized((0.2, 0.2, 0.2), (0.8, 0.8, 0.8), config)).to_list()
    assert norm.exposure == pytest.approx(2.0, abs=1e-12)
    np.testing.assert_allclose(norm.matrix, np.array(fit.color_matrix) * 0.25, atol=1e-12)
    assert settled(fit.normalized((0.0, 0.0, 0.0), (0.5, 0.5, 0.5), config)) is NOTHING

    degenerate = tuple(((0.5, 0.5, 0.5), tuple(r.tolist())) for r in reference)
    match Calibration.fit(degenerate):
        case Error((Fault(reason=Reason.FAILED | Reason.OUTSIDE),)):
            pass
        case other:
            pytest.fail(f"Expected FAILED or OUTSIDE fault for singular fit, got {other!r}")

    with pytest.raises(ValueError, match=r"\("):
        Calibration(color_matrix=((1.0, 0.0, 0.0), (0.0, 1.0, 0.0), (0.0, 0.0, 1e-18)))


def test_converted_colors_matches_ocio_and_refuses_overflow() -> None:
    """converted_colors transforms finite rows accurately and refuses float32 overflow."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    rows = ((0.5, 0.25, 0.125), (0.18, 0.18, 0.18))
    converted_rows = settled(converted_colors(config, REC709_SCENE, "ACEScg", rows))
    expected = np.array(rows, dtype=np.float32)
    config.getProcessor(REC709_SCENE, "ACEScg").getDefaultCPUProcessor().applyRGB(expected)
    np.testing.assert_allclose(converted_rows, expected, atol=1e-6)

    match converted_colors(config, REC709_SCENE, "ACEScg", ((1e300, 0.0, 0.0),)):
        case Error((Fault(reason=Reason.FAILED),)):
            pass
        case other:
            pytest.fail(f"Expected FAILED fault on float32 overflow, got {other!r}")
