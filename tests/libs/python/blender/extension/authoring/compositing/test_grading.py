"""Compositor color transforms, grading and interpolation against OpenColorIO and colorimetric references."""

from collections.abc import Callable

import bpy
from colour.models import eotf_inverse_ST2084, eotf_ST2084
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
from rasm.nodes.expressions.values import combine_color, combine_xyz, Expr
from rasm.nodes.geometry.attributes import named_attribute
from rasm.nodes.geometry.evaluation import evaluate_fields

from rasm.addons.addon import Addon
from rasm.blender_host.pixels import assert_pixels_close
from rasm.compositing.color import grading, luts, transforms
from rasm.compositing.color.luts import curved
from rasm.compositing.color.transforms import from_ycc, hsy, logarithmic, matrixed, nonnegative, preserved, ycc
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.records import Mix
from rasm.rasters.color.lattices import Lattice
from rasm.rasters.color.processors import lin_to_log
from rasm.records.faults import Outcome
from rasm.testing.outcomes import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _ocio_rgb(config: PyOpenColorIO.Config, transform: PyOpenColorIO.Transform, values: NDArray[numpy.float32], /) -> NDArray[numpy.float32]:
    rgb = numpy.array(values, copy=True, order="C")
    config.getProcessor(transform, PyOpenColorIO.TRANSFORM_DIR_FORWARD).getDefaultCPUProcessor().applyRGB(rgb)
    return rgb


# --- [TESTS] ----------------------------------------------------------------------------


def test_ycc_nonnegative_preserved_and_matrixed_invariants(addon: Addon) -> None:
    """Check one-way luma and chroma, channel order, and an OpenColorIO matrix."""
    weights = (0.2126, 0.7152, 0.0722)
    rgb = numpy.array([[0.18, 0.42, 0.75], [0.9, 0.1, 0.3], [0.05, 0.85, 0.2], [0.5, 0.5, 0.5]], dtype=numpy.float32)
    neg_rgb = numpy.array([[0.6, -0.2, 0.2], [0.4, 0.3, 0.2], [-0.1, -0.2, -0.3], [0.2, 0.2, 0.2]], dtype=numpy.float32)
    shaped = numpy.power(rgb, 1.4).astype(numpy.float32)

    c = named_attribute("c", bpy.types.NodeSocketVector)
    neg = named_attribute("neg", bpy.types.NodeSocketVector)
    sh = named_attribute("sh", bpy.types.NodeSocketVector)
    hue = named_attribute("hue")

    y, cb, cr = ycc(c, weights)
    ycc_rt = from_ycc(y, cb, cr, weights)
    nn = nonnegative(neg)
    pres = preserved(c, sh, hue)

    mat_tx = PyOpenColorIO.MatrixTransform([1.1, 0.1, -0.05, 0.0, -0.05, 0.95, 0.1, 0.0, 0.02, -0.08, 1.08, 0.0, 0.0, 0.0, 0.0, 1.0], [0.02, -0.01, 0.03, 0.0])
    config = PyOpenColorIO.Config.CreateRaw()
    m_vals = settled(transforms.matrix_values(config, mat_tx))
    red, green, blue, offset = (combine_xyz(*msgspec.convert(m_vals[channel], tuple[float, float, float])) for channel in ("red", "green", "blue", "offset"))
    mat_out = matrixed(c, (red, green, blue), offset)

    luma, blue_difference, red_difference, out_ycc, out_nn, out_pres, out_mat = settled(
        evaluate_fields(addon.manifest.id, {"c": rgb, "neg": neg_rgb, "sh": shaped, "hue": numpy.ones(len(rgb), dtype=numpy.float32)}, y, cb, cr, ycc_rt, nn, pres, mat_out)
    )

    expected_luma = rgb @ numpy.asarray(weights)
    numpy.testing.assert_allclose(luma, expected_luma, atol=1e-6)
    numpy.testing.assert_allclose(blue_difference, (rgb[:, 2] - expected_luma) / 1.8556, atol=1e-6)
    numpy.testing.assert_allclose(red_difference, (rgb[:, 0] - expected_luma) / 1.5748, atol=1e-6)
    numpy.testing.assert_allclose(out_ycc, rgb, atol=1e-5)
    numpy.testing.assert_allclose(out_nn, [[0.4, 0.0, 0.2], [0.4, 0.3, 0.2], [0.0, 0.0, 0.0], [0.2, 0.2, 0.2]], atol=1e-6)

    def hue_share(values: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
        ordered = numpy.sort(values, axis=-1)
        span = ordered[..., 2] - ordered[..., 0]
        share = numpy.zeros(span.shape, dtype=numpy.float32)
        numpy.divide(ordered[..., 1] - ordered[..., 0], span, out=share, where=span > 1e-6)
        return share

    numpy.testing.assert_array_equal(numpy.argsort(out_pres[:3], axis=-1), numpy.argsort(rgb[:3], axis=-1))
    numpy.testing.assert_allclose(hue_share(out_pres[:3]), hue_share(rgb[:3]), atol=1e-4)
    numpy.testing.assert_allclose(out_mat, _ocio_rgb(config, mat_tx, rgb), atol=1e-5)


def test_cdl_primary_gamut_compression_and_st2084_match_ocio_and_colour_oracles(addon: Addon) -> None:
    """Compare native grading and HDR transfer with OpenColorIO and Colour."""
    config = PyOpenColorIO.Config.CreateRaw()
    rgb = numpy.array([[0.05, 0.18, 0.6], [0.8, 0.2, 0.05], [1.4, -0.15, 0.3], [0.18, 0.18, 0.18]], dtype=numpy.float32)
    pos_rgb = numpy.array([[0.01, 0.1, 0.5], [0.001, 0.18, 1.0], [0.25, 0.75, 0.95], [0.0, 0.0, 0.0]], dtype=numpy.float32)

    c = named_attribute("c", bpy.types.NodeSocketVector)
    col_c = combine_color(c["X"], c["Y"], c["Z"])
    p = named_attribute("p", bpy.types.NodeSocketVector)

    cdl_expr = transforms.cdl(c, combine_xyz(1.2, 0.9, 1.05), combine_xyz(0.03, -0.02, 0.01), combine_xyz(1.1, 0.95, 1.02), 1.15)
    linear = grading.Linear(
        offset=grading.Shift(color=(1.02, 0.99, 1.01)), gain=grading.Gain(color=(2.0**0.4, 2.0**-0.2, 2.0**0.1)), contrast=grading.Contrast(color=(1.2, 1.0, 0.85), pivot=0.25), saturation=1.1
    )
    log = grading.Log(
        brightness=grading.Shift(color=(1.02, 0.99, 1.01), master=0.03),
        contrast=grading.Contrast(color=(1.1, 0.9, 1.05), master=1.2),
        gamma=grading.Strength(color=(1.1, 0.8, 1.2), master=1.1),
        saturation=1.3,
    )
    lift_gamma_gain = grading.LiftGammaGain(
        lift=grading.Shift(color=(1.02, 0.97, 1.01), master=0.02),
        gamma=grading.Strength(color=(1.1, 0.8, 1.2), master=1.1),
        gain=grading.Strength(color=(1.1, 0.9, 1.2), master=1.05),
        offset=grading.Shift(color=(1.01, 1.02, 0.97), master=0.01),
        saturation=0.7,
    )
    rgc_expr = transforms.gamut_compression(
        col_c,
        limits=(combine_xyz(1.147)["X"], combine_xyz(1.264)["X"], combine_xyz(1.312)["X"]),
        thresholds=(combine_xyz(0.815)["X"], combine_xyz(0.803)["X"], combine_xyz(0.880)["X"]),
        power=combine_xyz(1.2)["X"],
    )
    pq_fwd = transforms.st2084(p, PyOpenColorIO.TRANSFORM_DIR_FORWARD)
    codes = numpy.asarray(eotf_inverse_ST2084(pos_rgb * 10000.0), dtype=numpy.float32)
    pq_inverse = transforms.st2084(named_attribute("encoded", bpy.types.NodeSocketVector), PyOpenColorIO.TRANSFORM_DIR_INVERSE)
    eetf_out = transforms.eetf(named_attribute("encoded", bpy.types.NodeSocketVector), source=4000.0, target=1000.0)

    out_cdl, out_linear, out_log, out_video, out_rgc, out_pq_fwd, out_pq_inverse, out_eetf = settled(
        evaluate_fields(addon.manifest.id, {"c": rgb, "p": pos_rgb, "encoded": codes}, cdl_expr, linear(c), log(c, 0.4), lift_gamma_gain(c), rgc_expr, pq_fwd, pq_inverse, eetf_out)
    )

    cdl_tx = PyOpenColorIO.CDLTransform(slope=[1.2, 0.9, 1.05], offset=[0.03, -0.02, 0.01], power=[1.1, 0.95, 1.02], sat=1.15)
    cdl_tx.setStyle(PyOpenColorIO.CDL_NO_CLAMP)
    numpy.testing.assert_allclose(out_cdl, _ocio_rgb(config, cdl_tx, rgb), atol=1e-4)

    prim_val = PyOpenColorIO.GradingPrimary(PyOpenColorIO.GRADING_LIN)
    prim_val.offset = PyOpenColorIO.GradingRGBM(0.02, -0.01, 0.01, 0.0)
    prim_val.exposure = PyOpenColorIO.GradingRGBM(0.4, -0.2, 0.1, 0.0)
    prim_val.contrast = PyOpenColorIO.GradingRGBM(1.2, 1.0, 0.85, 1.0)
    prim_val.pivot = 0.25
    prim_val.saturation = 1.1
    prim_tx = PyOpenColorIO.GradingPrimaryTransform(prim_val, PyOpenColorIO.GRADING_LIN)
    numpy.testing.assert_allclose(out_linear, _ocio_rgb(config, prim_tx, rgb), atol=2e-4)

    log_val = PyOpenColorIO.GradingPrimary(PyOpenColorIO.GRADING_LOG)
    brightness_unit = 1023.0 / 6.25
    log_val.brightness = PyOpenColorIO.GradingRGBM(0.02 * brightness_unit, -0.01 * brightness_unit, 0.01 * brightness_unit, 0.03 * brightness_unit)
    log_val.contrast = PyOpenColorIO.GradingRGBM(1.1, 0.9, 1.05, 1.2)
    log_val.gamma = PyOpenColorIO.GradingRGBM(1.1, 0.8, 1.2, 1.1)
    log_val.pivot = -0.2
    log_val.saturation = 1.3
    numpy.testing.assert_allclose(out_log, _ocio_rgb(config, PyOpenColorIO.GradingPrimaryTransform(log_val, PyOpenColorIO.GRADING_LOG), rgb), atol=3e-4)

    video_val = PyOpenColorIO.GradingPrimary(PyOpenColorIO.GRADING_VIDEO)
    video_val.lift = PyOpenColorIO.GradingRGBM(0.02, -0.03, 0.01, 0.02)
    video_val.gamma = PyOpenColorIO.GradingRGBM(1.1, 0.8, 1.2, 1.1)
    video_val.gain = PyOpenColorIO.GradingRGBM(1.1, 0.9, 1.2, 1.05)
    video_val.offset = PyOpenColorIO.GradingRGBM(0.01, 0.02, -0.03, 0.01)
    video_val.saturation = 0.7
    numpy.testing.assert_allclose(out_video, _ocio_rgb(config, PyOpenColorIO.GradingPrimaryTransform(video_val, PyOpenColorIO.GRADING_VIDEO), rgb), atol=3e-4)

    rgc_tx = PyOpenColorIO.FixedFunctionTransform(PyOpenColorIO.FIXED_FUNCTION_ACES_GAMUT_COMP_13, [1.147, 1.264, 1.312, 0.815, 0.803, 0.880, 1.2])
    numpy.testing.assert_allclose(out_rgc[:, :3], _ocio_rgb(config, rgc_tx, rgb), atol=2e-4)

    numpy.testing.assert_allclose(out_pq_fwd, codes, atol=1e-4)
    numpy.testing.assert_allclose(out_pq_inverse, pos_rgb, atol=2e-4)
    compressed = numpy.asarray(eotf_ST2084(out_eetf))
    numpy.testing.assert_allclose(compressed[pos_rgb >= 0.4], 1000.0, atol=0.5)
    numpy.testing.assert_allclose(compressed[pos_rgb <= 0.01], pos_rgb[pos_rgb <= 0.01] * 10000.0, atol=0.1)
    assert numpy.all(numpy.diff(compressed.flat[numpy.argsort(pos_rgb, axis=None)]) >= -0.01)


def test_compositor_logarithmic_hsy_tone_lut_and_zero_alpha_match_ocio(
    eval_graph: Callable[[Callable[[GraphInputs], Outcome[Expr]], NDArray[numpy.float32], Mix], NDArray[numpy.float32]], ocio_config: PyOpenColorIO.Config
) -> None:
    """Compare log, tone, and LUT pixels and preserve alpha through HSY."""
    plane = numpy.array(
        [
            [[0.05, 0.18, 0.50, 1.0], [0.40, 0.20, 0.08, 0.5], [0.18, 0.18, 0.18, 1.0], [0.30, 0.12, 0.06, 0.0]],
            [[0.90, 0.30, 0.10, 1.0], [-0.001, 0.0, 0.002, 1.0], [1.50, 0.80, 0.40, 1.0], [0.12, 0.24, 0.36, 0.0]],
        ],
        dtype=numpy.float32,
    )

    def logged(shell: GraphInputs) -> Outcome[Expr]:
        return logarithmic(PyOpenColorIO.TRANSFORM_DIR_FORWARD, shell.color)

    log_rt = eval_graph(lambda shell: logged(shell).bind(lambda term: logarithmic(PyOpenColorIO.TRANSFORM_DIR_INVERSE, term)), plane, Mix.STRAIGHT)
    assert_pixels_close(log_rt, plane, atol=2e-3, label="logarithmic-roundtrip")

    log_fwd = eval_graph(logged, plane, Mix.REPLACE)
    assert_pixels_close(log_fwd[..., :3], _ocio_rgb(ocio_config, lin_to_log(), plane[..., :3]), atol=2e-3, label="logarithmic-vs-ocio")

    def hsy_roundtrip(shell: GraphInputs) -> Outcome[Expr]:
        return hsy(shell.config, PyOpenColorIO.TRANSFORM_DIR_FORWARD, shell.color).bind(lambda term: hsy(shell.config, PyOpenColorIO.TRANSFORM_DIR_INVERSE, term))

    hsy_rt = eval_graph(hsy_roundtrip, plane, Mix.STRAIGHT)
    assert_pixels_close(hsy_rt[:, :3, :3], plane[:, :3, :3], atol=3e-3, label="hsy-roundtrip")
    assert_pixels_close(hsy_rt[:, 3, 3], numpy.zeros(2, dtype=numpy.float32), atol=1e-5, label="hsy-zero-alpha")

    opaque = numpy.concatenate([plane[..., :3], numpy.ones((*plane.shape[:2], 1), dtype=numpy.float32)], axis=-1)

    def zone(rgb: tuple[float, float, float], master: float, start: float, width: float) -> grading.Zone:
        reach = grading.Zone.reach
        red, green, blue = ((value - 1.0 + reach) / reach for value in rgb)
        gain, onset, span = (combine_xyz(value)["X"] for value in (master, start, width))
        return grading.Zone(color=(red, green, blue), master=gain, start=onset, width=span)

    def tone(shell: GraphInputs) -> Outcome[Expr]:
        return grading.tone(
            shell.color,
            blacks=zone((1.05, 0.98, 1.0), 1.04, 0.0, 4.0),
            shadows=zone((0.95, 1.0, 1.08), 1.05, 2.0, 7.0),
            midtones=zone((1.1, 0.96, 1.02), 1.08, 0.0, 4.0),
            highlights=zone((0.92, 1.04, 1.0), 0.94, -2.0, 9.0),
            whites=zone((1.0, 1.05, 0.95), 0.96, 0.0, 8.0),
            contrast=combine_xyz(1.15)["X"],
        )

    tone_out = eval_graph(tone, opaque, Mix.REPLACE)
    gt = PyOpenColorIO.GradingTone(PyOpenColorIO.GRADING_LIN)
    gt.blacks = PyOpenColorIO.GradingRGBMSW(1.05, 0.98, 1.0, 1.04, 0.0, 4.0)
    gt.shadows = PyOpenColorIO.GradingRGBMSW(0.95, 1.0, 1.08, 1.05, 2.0, -5.0)
    gt.midtones = PyOpenColorIO.GradingRGBMSW(1.1, 0.96, 1.02, 1.08, 0.0, 4.0)
    gt.highlights = PyOpenColorIO.GradingRGBMSW(0.92, 1.04, 1.0, 0.94, -2.0, 7.0)
    gt.whites = PyOpenColorIO.GradingRGBMSW(1.0, 1.05, 0.95, 0.96, 0.0, 8.0)
    gt.scontrast = 1.15
    tone_tx = PyOpenColorIO.GradingToneTransform(gt, PyOpenColorIO.GRADING_LIN)
    assert_pixels_close(tone_out[..., :3], _ocio_rgb(ocio_config, tone_tx, opaque[..., :3]), atol=3e-3, label="tone-vs-ocio")

    unit_plane = numpy.clip(opaque, 0.0, 1.0)
    cdl_tx = PyOpenColorIO.CDLTransform(slope=[1.15, 0.95, 1.05], offset=[0.02, -0.01, 0.01], power=[1.05, 0.98, 1.02], sat=1.1)
    lut_out = eval_graph(lambda shell: luts.latticed("lut_probe", "LutProbe", shell.config, cdl_tx, Lattice(size=17), shell.color), unit_plane, Mix.REPLACE)
    assert_pixels_close(lut_out[..., :3], _ocio_rgb(ocio_config, cdl_tx, unit_plane[..., :3]), atol=5e-3, label="tetrahedral-lut-vs-ocio")

    r_pts, g_pts, b_pts = settled(curved(ocio_config, cdl_tx, (0.0, 1.0), count=33))
    ramp_in = numpy.repeat(numpy.linspace(0.0, 1.0, 33, dtype=numpy.float32)[:, None], 3, axis=-1)
    expected_curves = _ocio_rgb(ocio_config, cdl_tx, ramp_in)
    xs, ys = numpy.moveaxis(numpy.asarray((r_pts, g_pts, b_pts), dtype=numpy.float32), -1, 0)
    numpy.testing.assert_allclose(xs.T, ramp_in, atol=1e-6)
    numpy.testing.assert_allclose(ys.T, expected_curves, atol=1e-4)
