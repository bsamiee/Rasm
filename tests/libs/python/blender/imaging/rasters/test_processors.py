"""Viewing pipelines and color spaces of OpenColorIO configurations."""

from copy import deepcopy
from functools import partial

from expression import NOTHING, Some
import numpy
import PyOpenColorIO

from rasm.rasters.color import processors
from rasm.rasters.color.colorimetry import WhitePoint
from rasm.rasters.color.colour_science import colour
from rasm.rasters.color.processors import basis, converted, curve_transform, lin_to_log, luma, processor, REC709_SCENE, WorkingSpace
from rasm.rasters.color.viewing import captured_scene_source, converted_image, DisplayView
from rasm.rasters.errors import RasterReason
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------

# --- [DISPLAY_VIEWS]


def test_a_display_whose_only_active_view_is_raw_still_names_its_space(ocio_config: PyOpenColorIO.Config) -> None:
    """Raw shows data, so an image saved from it takes the space the inactive views state, while no view is left to encode through."""
    display = "sRGB - Display"
    assert settled(DisplayView.encoding(ocio_config, display)) == display
    config = deepcopy(ocio_config)
    config.setActiveViews("Raw")
    (space,) = DisplayView(display=display, view="Raw").display_colorspace(config).to_list()
    assert space.getName() == display
    refused(DisplayView.encoding(config, display), Reason.ABSENT)


def test_a_view_applies_its_curve_then_exposure_and_gamma_last(ocio_config: PyOpenColorIO.Config) -> None:
    """Blender's order: a stop doubles what the curve gives and gamma raises the display color to 1/gamma, all over straight color."""
    view = partial(DisplayView, display="sRGB - Display", view="Un-tone-mapped")
    dim, bright = (numpy.full((2, 2, 4), color, dtype=numpy.float32) for color in ((0.125, 0.25, 0.0625, 0.5), (0.25, 0.5, 0.125, 0.5)))
    numpy.testing.assert_allclose(settled(view(exposure=1.0).form(ocio_config, dim)), settled(view().form(ocio_config, bright)), atol=1e-5)

    opaque = numpy.full((2, 2, 3), (0.2, 0.4, 0.6), dtype=numpy.float32)
    numpy.testing.assert_allclose(settled(view(gamma=2.0).form(ocio_config, opaque)), numpy.sqrt(settled(view().form(ocio_config, opaque))), atol=1e-5)

    curve = numpy.linspace(0.0, 1.0, 257, dtype=numpy.float32) ** 2
    gray = numpy.full((2, 2, 3), 0.18, dtype=numpy.float32)
    numpy.testing.assert_allclose(settled(view(exposure=1.0, curve_lut=curve).form(ocio_config, gray)), settled(view(curve_lut=2.0 * curve).form(ocio_config, gray)), atol=1e-4)
    refused(view(curve_lut=curve[:1]).processor(ocio_config), RasterReason.SHAPE_MISMATCH)


def test_a_straight_curve_leaves_highlights_past_its_end(ocio_config: PyOpenColorIO.Config) -> None:
    """Curves reach from 0 to 1, and light goes on along their last slope."""
    view = partial(DisplayView, display="sRGB - Display", view="ACES 2.0 - SDR 100 nits (Rec.709)")
    ramp = numpy.repeat(numpy.array([[0.18, 1.0, 4.0, 16.0]], dtype=numpy.float32)[..., None], 3, axis=-1)
    straight = numpy.linspace(0.0, 1.0, 65, dtype=numpy.float32)
    numpy.testing.assert_allclose(settled(view(curve_lut=straight).form(ocio_config, ramp)), settled(view().form(ocio_config, ramp)), atol=1e-5)


def test_white_balance_turns_paper_under_a_lamp_white(ocio_config: PyOpenColorIO.Config) -> None:
    """Light of 3200 K falls on a gray card, and a balance for 3200 K shows the card gray."""
    lamp = WhitePoint(temperature=3200.0)
    card = 0.18 * settled(processors.rgb(ocio_config, PyOpenColorIO.ROLE_SCENE_LINEAR, lamp.xyz[None, None]))
    shown = settled(DisplayView(display="sRGB - Display", view="Un-tone-mapped", white_balance=lamp).form(ocio_config, card.astype(numpy.float32)))
    numpy.testing.assert_allclose(shown, float(shown.mean()), atol=1e-3)


# --- [COLOR_SPACES]


def test_a_working_space_keeps_its_interop_id_where_names_differ(ocio_config: PyOpenColorIO.Config) -> None:
    """ITU-R BT.2020 weights light by 0.2627, 0.6780 and 0.0593, whatever a config calls the space."""
    space = WorkingSpace(name="NonExistentAlias", interop_id="lin_rec2020_scene")
    numpy.testing.assert_allclose(settled(luma(ocio_config, space)), [0.2627, 0.6780, 0.0593], atol=5e-4)


def test_a_basis_matches_bt709_and_is_refused_for_coded_color(ocio_config: PyOpenColorIO.Config) -> None:
    """Only linear light has a matrix to XYZ, so values under a display curve have none."""
    numpy.testing.assert_allclose(settled(basis(ocio_config, REC709_SCENE)), colour.models.RGB_COLOURSPACE_BT709.matrix_RGB_to_XYZ, atol=2e-4)
    refused(basis(ocio_config, "sRGB - Display"), Reason.INVALID)


def test_native_colorspace_names_take_precedence_over_interop_identifiers() -> None:
    """Resolve a string through native names and roles while a stored WorkingSpace keeps its explicit interop identity."""
    config = PyOpenColorIO.Config()
    config.addColorSpace(PyOpenColorIO.ColorSpace(name="Scene", interopID=REC709_SCENE))
    config.addColorSpace(PyOpenColorIO.ColorSpace(name="Target"))
    source = settled(WorkingSpace.of(config, REC709_SCENE))
    config.setRole(REC709_SCENE, "Target")
    assert settled(processors.color_space(config, REC709_SCENE)).getName() == "Target"
    assert settled(source.space_name(config)) == "Scene"


def test_a_change_of_color_space_leaves_data_as_it_is(ocio_config: PyOpenColorIO.Config) -> None:
    """Normals and masks are no colors, whether they come from a data space or go to one."""
    pixels = numpy.array([[[0.5, 0.25, 0.125, 1.0]]], dtype=numpy.float32)
    data = ImageFile(pixels=pixels, colorspace="Raw")
    assert settled(captured_scene_source(ocio_config, data.colorspace)) is NOTHING
    assert settled(converted_image(ocio_config, "ACEScg", data, source=NOTHING)) is data
    (light,) = settled(captured_scene_source(ocio_config, REC709_SCENE)).to_list()
    tagged = settled(converted_image(ocio_config, "Raw", ImageFile(pixels=pixels, colorspace=REC709_SCENE), source=Some(light)))
    assert tagged.colorspace == "Raw"
    numpy.testing.assert_array_equal(tagged.pixels, pixels)


# --- [TRANSFORMS]


def test_lin_to_log_counts_stops_from_middle_gray() -> None:
    """OpenColorIO's linear grading controls put 0.18 at zero and one unit to a stop."""
    grays = numpy.array([[0.18, 0.36, 1.44]], dtype=numpy.float32)
    numpy.testing.assert_allclose(settled(converted(PyOpenColorIO.Config.CreateRaw(), lin_to_log(), grays)), [[0.0, 1.0, 3.0]], atol=2e-3)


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
    color = numpy.array(((0.05, 0.25, 0.6), (0.71, 0.13, 0.02)), dtype=numpy.float32)
    nested = PyOpenColorIO.GroupTransform([PyOpenColorIO.GroupTransform([PyOpenColorIO.ColorSpaceTransform(src="$SOURCE_COLORSPACE", dst=target)])])
    for source in (scene, target, scene):
        expected = color.copy()
        ocio_config.getProcessor(source, target).getDefaultCPUProcessor().applyRGB(expected)
        found = settled(converted(ocio_config, nested, color, context=PyOpenColorIO.Context(stringVars={"SOURCE_COLORSPACE": source})))
        numpy.testing.assert_allclose(found, expected, atol=1e-6)
    assert "SOURCE_COLORSPACE" not in dict(ocio_config.getCurrentContext().getStringVars())
