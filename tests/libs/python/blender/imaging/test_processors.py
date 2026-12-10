"""OCIO viewing pipelines, log-stop transforms, linear RGB bases, image conversions, and HDR/PQ predicates."""

import colour
from expression import Error, NOTHING, Some
import numpy as np
import PyOpenColorIO
import pytest

from rasm_imaging import basis, bracketed, captured_scene_source, converted, converted_image, DisplayView, GRAY, hdr, ImageFile, lin_to_log, luma, pq, processors, REC709_SCENE, rendering_basis
from rasm_records import Fault, Reason
from rasm_testing import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _display_config_with_matrix(name: str, values: list[float], offset: list[float] | None = None) -> PyOpenColorIO.Config:
    config = PyOpenColorIO.Config()
    config.setVersion(2, 0)
    interchange = PyOpenColorIO.ColorSpace(PyOpenColorIO.REFERENCE_SPACE_DISPLAY, name="CIE-XYZ-D65")
    transform = PyOpenColorIO.MatrixTransform(matrix=values, offset=offset or [0.0, 0.0, 0.0, 0.0])
    space = PyOpenColorIO.ColorSpace(PyOpenColorIO.REFERENCE_SPACE_DISPLAY, name=name, toReference=transform)
    config.addColorSpace(interchange)
    config.addColorSpace(space)
    config.setRole(PyOpenColorIO.ROLE_INTERCHANGE_DISPLAY, "CIE-XYZ-D65")
    return config


# --- [DISPLAY_VIEW]


def test_display_view_encoding_data_and_inverse_gamma_boundaries() -> None:
    """DisplayView resolves matrix-only encoding and data views and clamps zero gamma safely."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    encoding = settled(DisplayView.encoding(config, "sRGB - Display"))
    assert encoding == "sRGB - Display"
    (pair,) = settled(DisplayView.for_encoding(config, "sRGB - Display")).to_list()
    assert pair[0].view == "Un-tone-mapped"
    (data_view,) = DisplayView.data(config, "sRGB - Display").to_list()
    assert data_view.view == "Raw"

    assert DisplayView(display="sRGB - Display", view="Raw", gamma=2.0).inverse_gamma == pytest.approx(0.5)
    assert DisplayView(display="sRGB - Display", view="Raw", gamma=0.0).inverse_gamma == pytest.approx(1.0 / float(np.spacing(np.float32(1))))

    raw_only = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    raw_only.setActiveViews("Raw")
    match DisplayView.encoding(raw_only, "sRGB - Display"):
        case Error((Fault(reason=Reason.ABSENT),)):
            pass
        case other:
            pytest.fail(f"Expected ABSENT fault for Raw-only display, got {other!r}")


def test_display_view_exposure_gamma_and_image_tagging() -> None:
    """Exposure shifts linear input by 2**stops, gamma raises display output to 1/gamma, and image tags colorspace."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    base = DisplayView(display="sRGB - Display", view="Un-tone-mapped")
    brighter = DisplayView(display="sRGB - Display", view="Un-tone-mapped", exposure=1.0)
    gammad = DisplayView(display="sRGB - Display", view="Un-tone-mapped", gamma=2.0)

    half = np.full((2, 2, 4), (0.125, 0.25, 0.0625, 0.5), dtype=np.float32)
    doubled = half.copy()
    doubled[..., :3] *= 2.0
    np.testing.assert_allclose(settled(brighter.form(config, half)), settled(base.form(config, doubled)), atol=1e-5)

    opaque = np.full((2, 2, 3), (0.2, 0.4, 0.6), dtype=np.float32)
    formed_base = settled(base.form(config, opaque))
    formed_gamma = settled(gammad.form(config, opaque))
    np.testing.assert_allclose(formed_gamma, np.power(formed_base, 0.5), atol=1e-5)

    img = settled(base.image(config, half))
    assert img.colorspace == "sRGB - Display"
    np.testing.assert_array_equal(img.pixels[..., 3], half[..., 3])


# --- [LIN_TO_LOG]


def test_lin_to_log_pins_scene_gray_to_zero_and_is_c1_continuous_at_break() -> None:
    """GRADING_LIN log transform maps GRAY to 0 stops, tracks log2 above break, and is C1 across linSideBreak."""
    config = PyOpenColorIO.Config.CreateRaw()
    transform = lin_to_log()
    probes = np.array([[GRAY, GRAY * 2.0, GRAY * 8.0]], dtype=np.float32)
    out = settled(converted(config, transform, probes))
    np.testing.assert_allclose(out[0], [0.0, 1.0, 3.0], atol=2e-3)

    br = transform.getLinSideBreakValue()[0]
    h = 1e-5
    seam = np.array([[br - 2 * h, br - h, br], [br, br + h, br + 2 * h]], dtype=np.float32)
    vals = settled(converted(config, transform, seam))
    assert vals[0, 2] == pytest.approx(vals[1, 0], abs=1e-6)
    left_slope = float((vals[0, 2] - vals[0, 1]) / h)
    right_slope = float((vals[1, 1] - vals[1, 0]) / h)
    assert left_slope == pytest.approx(right_slope, rel=2e-2)


# --- [BASIS_AND_CONVERSIONS]


def test_basis_and_luma_match_bt709_and_reject_nonlinear_offset_and_bad_primaries() -> None:
    """Linear basis matches BT.709 RGB-to-XYZ while rejecting nonlinear, offset, nonpositive-luma, and singular spaces."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    m = settled(basis(config, REC709_SCENE))
    np.testing.assert_allclose(m, colour.models.RGB_COLOURSPACE_BT709.matrix_RGB_to_XYZ, atol=2e-4)
    scene_basis = settled(basis(config, PyOpenColorIO.ROLE_SCENE_LINEAR))
    np.testing.assert_allclose(settled(luma(config)), scene_basis[1], atol=1e-12)
    np.testing.assert_allclose(settled(rendering_basis(config, REC709_SCENE)), m, atol=1e-12)

    match basis(config, "sRGB - Display"):
        case Error((Fault(reason=Reason.INVALID),)):
            pass
        case other:
            pytest.fail(f"Expected INVALID fault for nonlinear space, got {other!r}")

    offset_cfg = _display_config_with_matrix("Offset", [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1], offset=[0.1, 0.0, 0.0, 0.0])
    match basis(offset_cfg, "Offset"):
        case Error((Fault(reason=Reason.INVALID),)):
            pass
        case other:
            pytest.fail(f"Expected INVALID fault for offset matrix, got {other!r}")

    for name, mat in (
        ("NonPositiveLuma", [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]),
        ("Singular", [0.4, 0.4, 0.4, 0, 0.3, 0.3, 0.3, 0, 0.2, 0.2, 0.2, 0, 0, 0, 0, 1]),
    ):
        bad_cfg = _display_config_with_matrix(name, mat)
        match rendering_basis(bad_cfg, name):
            case Error((Fault(reason=Reason.INVALID),)):
                pass
            case other:
                pytest.fail(f"Expected INVALID fault for {name}, got {other!r}")


def test_captured_scene_source_converted_image_bracketed_and_hdr_pq_flags() -> None:
    """Data sources stay untouched; scene sources convert accurately; HDR and PQ predicates match OCIO metadata."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    assert settled(captured_scene_source(config, "Raw")) is NOTHING
    (captured,) = settled(captured_scene_source(config, REC709_SCENE)).to_list()

    raw_pixels = np.array([[[0.5, 0.25, 0.125, 1.0]]], dtype=np.float32)
    raw_file = ImageFile(pixels=raw_pixels, colorspace="Raw")
    assert settled(converted_image(config, "ACEScg", raw_file, source=NOTHING)) is raw_file

    scene_file = ImageFile(pixels=raw_pixels, colorspace=REC709_SCENE)
    to_aces = settled(converted_image(config, "ACEScg", scene_file, source=Some(captured)))
    assert to_aces.colorspace == "ACEScg"
    expected = raw_pixels[..., :3].copy()
    config.getProcessor(REC709_SCENE, "ACEScg").getDefaultCPUProcessor().applyRGB(expected)
    np.testing.assert_allclose(to_aces.pixels[..., :3], expected, atol=1e-5)

    to_data = settled(converted_image(config, "Raw", scene_file, source=Some(captured)))
    assert to_data.colorspace == "Raw"
    np.testing.assert_array_equal(to_data.pixels, raw_pixels)

    roundtrip = settled(converted(config, bracketed("ACEScg", processors.matrix(np.eye(3))), raw_pixels[..., :3]))
    np.testing.assert_allclose(roundtrip, raw_pixels[..., :3], atol=1e-5)

    srgb = config.getColorSpace("sRGB - Display")
    pq_space = config.getColorSpace("Rec.2100-PQ - Display")
    assert not hdr(srgb)
    assert not pq(srgb)
    assert hdr(pq_space)
    assert pq(pq_space)
