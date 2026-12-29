"""OCIO viewing pipelines, log-stop transforms, linear RGB bases, image conversions, and HDR/PQ predicates."""

from functools import partial

from expression import NOTHING, Some
import numpy
import PyOpenColorIO
import pytest

from rasm.rasters.color import processors
from rasm.rasters.color.colorimetry import WhitePoint
from rasm.rasters.color.colour_science import colour
from rasm.rasters.color.processors import basis, bracketed, color_space, converted, curve_transform, GRAY, hdr, lin_to_log, luma, pq, processor, REC709_SCENE, rendering_basis, WorkingSpace
from rasm.rasters.color.viewing import captured_scene_source, converted_image, DisplayView
from rasm.rasters.errors import RasterReason
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------

# --- [DISPLAY_VIEWS]


def test_display_view_encoding_data_and_inverse_gamma_boundaries(ocio_config: PyOpenColorIO.Config, raw_display_config: PyOpenColorIO.Config) -> None:
    """DisplayView resolves matrix-only encoding and data views and clamps zero gamma safely."""
    assert settled(DisplayView.encoding(ocio_config, "sRGB - Display")) == "sRGB - Display"
    (pair,) = settled(DisplayView.for_encoding(ocio_config, "sRGB - Display")).to_list()
    assert pair[0].view == "Un-tone-mapped"
    (data_view,) = DisplayView.data(ocio_config, "sRGB - Display").to_list()
    assert data_view.view == "Raw"

    assert [DisplayView(display="sRGB - Display", view="Raw", gamma=gamma).inverse_gamma for gamma in (2.0, 0.0)] == pytest.approx([0.5, 2**23])

    assert len(refused(DisplayView.encoding(raw_display_config, "sRGB - Display"), Reason.ABSENT)) == 1


def test_display_view_exposure_gamma_and_image_tagging(ocio_config: PyOpenColorIO.Config) -> None:
    """Exposure shifts linear input by 2**stops, gamma raises display output to 1/gamma, and image tags colorspace."""
    view = partial(DisplayView, display="sRGB - Display", view="Un-tone-mapped")
    base, brighter, gammad = view(), view(exposure=1.0), view(gamma=2.0)

    half = numpy.full((2, 2, 4), (0.125, 0.25, 0.0625, 0.5), dtype=numpy.float32)
    doubled = half.copy()
    doubled[..., :3] *= 2.0
    numpy.testing.assert_allclose(settled(brighter.form(ocio_config, half)), settled(base.form(ocio_config, doubled)), atol=1e-5)

    opaque = numpy.full((2, 2, 3), (0.2, 0.4, 0.6), dtype=numpy.float32)
    formed_base = settled(base.form(ocio_config, opaque))
    formed_gamma = settled(gammad.form(ocio_config, opaque))
    numpy.testing.assert_allclose(formed_gamma, numpy.power(formed_base, 0.5), atol=1e-5)

    img = settled(base.image(ocio_config, half))
    assert img.colorspace == "sRGB - Display"
    numpy.testing.assert_array_equal(img.pixels[..., 3], half[..., 3])


def test_working_space_interop_id_and_display_view_white_balance_and_curve_lut(ocio_config: PyOpenColorIO.Config) -> None:
    """WorkingSpace resolves by OCIO 2.5 interop_id first; DisplayView applies curves and Bradford white balance before exposure."""
    aces = WorkingSpace(name="NonExistentAlias", interop_id="lin_ap1_scene")
    assert settled(aces.resolved(ocio_config)).getName() == "ACEScg"
    numpy.testing.assert_allclose(settled(luma(ocio_config, aces)), [0.26767218, 0.67433999, 0.05798783], atol=5e-4)

    rec2020 = WorkingSpace(name="NonExistentAlias", interop_id="lin_rec2020_scene")
    numpy.testing.assert_allclose(settled(luma(ocio_config, rec2020)), [0.26270021, 0.67799807, 0.05930172], atol=5e-4)

    plane = numpy.full((2, 2, 3), (0.18, 0.18, 0.18), dtype=numpy.float32)
    display = "sRGB - Display"
    view = partial(DisplayView, display=display, view="Un-tone-mapped")
    lamp = WhitePoint(temperature=3200.0)
    base, warm = view(), view(white_balance=lamp)
    lut = numpy.linspace(0.0, 0.5, 65, dtype=numpy.float32)
    curved, copied = view(curve_lut=lut), view(curve_lut=lut.copy())
    assert curved == copied
    assert hash(curved) == hash(copied)

    out_base = settled(base.form(ocio_config, plane, working=aces))
    lit = 0.18 * settled(processors.rgb(ocio_config, aces, numpy.broadcast_to(lamp.xyz, plane.shape)))
    out_warm = settled(warm.form(ocio_config, lit.astype(numpy.float32), working=aces))
    out_curved = settled(curved.form(ocio_config, plane, working=aces))
    numpy.testing.assert_allclose(out_warm, out_base, atol=1e-3)
    assert float(out_curved.mean()) < float(out_base.mean())

    identity_lut = numpy.linspace(0.0, 1.0, 65, dtype=numpy.float32)
    hdr_ramp = numpy.array([[[0.18, 0.18, 0.18], [1.0, 1.0, 1.0], [4.0, 4.0, 4.0], [16.0, 16.0, 16.0]]], dtype=numpy.float32)
    aces_view = partial(DisplayView, display=display, view="ACES 2.0 - SDR 100 nits (Rec.709)")
    numpy.testing.assert_allclose(settled(aces_view(curve_lut=identity_lut).form(ocio_config, hdr_ramp, working=aces)), settled(aces_view().form(ocio_config, hdr_ramp, working=aces)), atol=1e-5)

    quad_lut = numpy.linspace(0.0, 1.0, 257, dtype=numpy.float32) ** numpy.float32(2.0)
    curved_then_exposed = view(exposure=1.0, curve_lut=quad_lut)
    twice_curve = view(curve_lut=2.0 * quad_lut)
    numpy.testing.assert_allclose(settled(curved_then_exposed.form(ocio_config, plane, working=aces)), settled(twice_curve.form(ocio_config, plane, working=aces)), atol=1e-4)

    bad_lut = view(curve_lut=numpy.array([0.0], dtype=numpy.float32))
    assert len(refused(bad_lut.processor(ocio_config, working=aces), RasterReason.SHAPE_MISMATCH)) == 1


# --- [COLOR_SPACES]


def test_basis_and_luma_match_bt709_and_reject_nonlinear_offset_and_bad_primaries(ocio_config: PyOpenColorIO.Config, display_interchange_config: PyOpenColorIO.Config) -> None:
    """Linear basis matches BT.709 RGB-to-XYZ while rejecting nonlinear, offset, nonpositive-luma, and singular spaces."""
    m = settled(basis(ocio_config, REC709_SCENE))
    numpy.testing.assert_allclose(m, colour.models.RGB_COLOURSPACE_BT709.matrix_RGB_to_XYZ, atol=2e-4)
    scene_basis = settled(basis(ocio_config, PyOpenColorIO.ROLE_SCENE_LINEAR))
    numpy.testing.assert_allclose(settled(luma(ocio_config)), scene_basis[1], atol=1e-12)
    numpy.testing.assert_allclose(settled(rendering_basis(ocio_config, REC709_SCENE)), m, atol=1e-12)

    assert len(refused(basis(ocio_config, "sRGB - Display"), Reason.INVALID)) == 1

    for operation, name, transform in (
        (basis, "Offset", PyOpenColorIO.MatrixTransform(offset=[0.1, 0.0, 0.0, 0.0])),
        (rendering_basis, "NonPositiveLuma", PyOpenColorIO.MatrixTransform()),
        (rendering_basis, "Singular", PyOpenColorIO.MatrixTransform(matrix=[0.4, 0.4, 0.4, 0, 0.3, 0.3, 0.3, 0, 0.2, 0.2, 0.2, 0, 0, 0, 0, 1])),
    ):
        display_interchange_config.addColorSpace(PyOpenColorIO.ColorSpace(PyOpenColorIO.REFERENCE_SPACE_DISPLAY, name=name, toReference=transform))
        assert len(refused(operation(display_interchange_config, name), Reason.INVALID)) == 1


def test_native_colorspace_names_take_precedence_over_interop_identifiers() -> None:
    """Resolve a string through native names and roles while a stored WorkingSpace keeps its explicit interop identity."""
    config = PyOpenColorIO.Config()
    scene = PyOpenColorIO.ColorSpace(name="Scene", interopID=REC709_SCENE)
    target = PyOpenColorIO.ColorSpace(name="Target")
    config.addColorSpace(scene)
    config.addColorSpace(target)
    source = settled(WorkingSpace.of(config, REC709_SCENE))
    config.setRole(REC709_SCENE, target.getName())
    assert settled(processors.color_space(config, REC709_SCENE)).getName() == target.getName()
    assert settled(source.resolved(config)).getName() == scene.getName()


def test_captured_scene_source_converted_image_bracketed_and_hdr_pq_flags(ocio_config: PyOpenColorIO.Config) -> None:
    """Data sources stay untouched; scene sources convert accurately; HDR and PQ predicates match OCIO metadata."""
    assert settled(captured_scene_source(ocio_config, "Raw")) is NOTHING
    (captured,) = settled(captured_scene_source(ocio_config, REC709_SCENE)).to_list()

    raw_pixels = numpy.array([[[0.5, 0.25, 0.125, 1.0]]], dtype=numpy.float32)
    raw_file = ImageFile(pixels=raw_pixels, colorspace="Raw")
    assert settled(converted_image(ocio_config, "ACEScg", raw_file, source=NOTHING)) is raw_file

    scene_file = ImageFile(pixels=raw_pixels, colorspace=REC709_SCENE)
    to_aces = settled(converted_image(ocio_config, "ACEScg", scene_file, source=Some(captured)))
    assert to_aces.colorspace == "ACEScg"
    expected = raw_pixels[..., :3].copy()
    ocio_config.getProcessor(REC709_SCENE, "ACEScg").getDefaultCPUProcessor().applyRGB(expected)
    numpy.testing.assert_allclose(to_aces.pixels[..., :3], expected, atol=1e-5)

    to_data = settled(converted_image(ocio_config, "Raw", scene_file, source=Some(captured)))
    assert to_data.colorspace == "Raw"
    numpy.testing.assert_array_equal(to_data.pixels, raw_pixels)

    roundtrip = settled(bracketed(ocio_config, "ACEScg", processors.matrix(numpy.eye(3))).bind(lambda transform: converted(ocio_config, transform, raw_pixels[..., :3])))
    numpy.testing.assert_allclose(roundtrip, raw_pixels[..., :3], atol=1e-5)

    spaces = tuple(settled(color_space(ocio_config, name)) for name in ("sRGB - Display", "Rec.2100-PQ - Display"))
    assert [(hdr(space), pq(space)) for space in spaces] == [(False, False), (True, True)]


# --- [TRANSFORMS]


def test_lin_to_log_pins_scene_gray_to_zero_and_is_c1_continuous_at_break(raw_ocio_config: PyOpenColorIO.Config) -> None:
    """GRADING_LIN log transform maps GRAY to 0 stops, tracks log2 above break, and is C1 across linSideBreak."""
    transform = lin_to_log()
    probes = numpy.array([[GRAY, GRAY * 2.0, GRAY * 8.0]], dtype=numpy.float32)
    out = settled(converted(raw_ocio_config, transform, probes))
    numpy.testing.assert_allclose(out[0], [0.0, 1.0, 3.0], atol=2e-3)

    br = transform.getLinSideBreakValue()[0]
    h = 1e-5
    seam = numpy.array([[br - 2 * h, br - h, br], [br, br + h, br + 2 * h]], dtype=numpy.float32)
    vals = settled(converted(raw_ocio_config, transform, seam))
    assert vals[0, 2] == pytest.approx(vals[1, 0], abs=1e-6)
    left_slope = float((vals[0, 2] - vals[0, 1]) / h)
    right_slope = float((vals[1, 1] - vals[1, 0]) / h)
    assert left_slope == pytest.approx(right_slope, rel=2e-2)


def test_distinct_curve_interiors_on_one_config(ocio_config: PyOpenColorIO.Config) -> None:
    """Equal endpoints and extrapolation slopes must not make two grading curves share a processor."""
    ramp = numpy.linspace(0.0, 1.0, 5, dtype=numpy.float32)
    graded = ramp.copy()
    graded[2] = 0.375
    for table in (ramp, graded, ramp):
        group = PyOpenColorIO.GroupTransform([settled(curve_transform(table))])
        pixels = numpy.repeat(ramp[:, None], 3, axis=1)
        settled(processor(ocio_config, group)).getDefaultCPUProcessor().applyRGB(pixels)
        numpy.testing.assert_allclose(pixels, numpy.repeat(table[:, None], 3, axis=1))


def test_nested_processor_uses_the_caller_context_without_mutating_config(ocio_config: PyOpenColorIO.Config) -> None:
    """A nested transform must use the supplied OpenColorIO context in isolation."""
    scene, target = PyOpenColorIO.ROLE_SCENE_LINEAR, PyOpenColorIO.ROLE_COLOR_PICKING
    variable = "SOURCE_COLORSPACE"
    color = numpy.array(((0.05, 0.25, 0.6), (0.71, 0.13, 0.02)), dtype=numpy.float32)
    transform = PyOpenColorIO.ColorSpaceTransform(src=f"${variable}", dst=target)
    nested = PyOpenColorIO.GroupTransform([PyOpenColorIO.GroupTransform([transform])])
    before = dict(ocio_config.getCurrentContext().getStringVars())

    for source in (scene, target, scene):
        context = PyOpenColorIO.Context(stringVars={variable: source})
        expected = color.copy()
        ocio_config.getProcessor(source, target).getDefaultCPUProcessor().applyRGB(expected)
        numpy.testing.assert_allclose(settled(converted(ocio_config, nested, color, context=context)), expected, atol=1e-6)
    assert dict(ocio_config.getCurrentContext().getStringVars()) == before
