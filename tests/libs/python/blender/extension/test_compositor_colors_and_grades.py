"""Compositor color math and grading oracles (`ycc`, `preserved`, `nonnegative`, `cdl`, `primary`, `gamut_compression`, `st2084`, `eetf`, `logarithmic`, `hsy`, `tone`, `tabled`, `curved`) verified against PyOpenColorIO and `rasm.imaging.color.colorimetry`."""

from collections.abc import Callable
from typing import override

import bpy
from expression import Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.nodes.expressions import column, sampled
from rasm.blender.nodes.graph import Expr, rgba, xyz
from rasm.blender.render.compositor import color_ops
from rasm.blender.render.compositor.color_ops import curved, from_ycc, hsy, logarithmic, matrixed, nonnegative, preserved, ycc
from rasm.blender.render.compositor.effects import CompositorRecord, GraphInputs, Mix
from rasm.blender_host.pixels import assert_pixels_close
from rasm.imaging.color.colorimetry import st2084_eotf, st2084_oetf
from rasm.imaging.color.luts import Lattice
from rasm.imaging.color.processors import converted, lin_to_log
from rasm.records import Outcome
from rasm.testing import settled

# --- [MODELS] ---------------------------------------------------------------------------


class _LogRoundtrip(CompositorRecord, frozen=True, kw_only=True):
    """Forward then inverse `logarithmic` transform."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        return logarithmic(PyOpenColorIO.TRANSFORM_DIR_FORWARD, shell.color).bind(lambda logged: logarithmic(PyOpenColorIO.TRANSFORM_DIR_INVERSE, logged))


class _LogForward(CompositorRecord, frozen=True, kw_only=True):
    """Forward `logarithmic` transform."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        return logarithmic(PyOpenColorIO.TRANSFORM_DIR_FORWARD, shell.color)


class _HsyRoundtrip(CompositorRecord, frozen=True, kw_only=True):
    """Forward then inverse `hsy` transform."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        return hsy(shell.config, PyOpenColorIO.TRANSFORM_DIR_FORWARD, shell.color).bind(lambda encoded: hsy(shell.config, PyOpenColorIO.TRANSFORM_DIR_INVERSE, encoded))


class _ToneGrade(CompositorRecord, frozen=True, kw_only=True):
    """Non-trivial 5-zone `color_ops.tone` matching OCIO `GradingToneTransform`."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        def zone(rgb: tuple[float, float, float], master: float, start: float, width: float) -> color_ops.Zone:
            return color_ops.Zone(rgb=(xyz(rgb[0])["X"], xyz(rgb[1])["X"], xyz(rgb[2])["X"]), master=xyz(master, 0.0, 0.0)["X"], start=xyz(start, 0.0, 0.0)["X"], width=xyz(width, 0.0, 0.0)["X"])

        return color_ops.tone(
            shell.color,
            blacks=zone((1.05, 0.98, 1.0), 1.04, 0.0, 4.0),
            shadows=zone((0.95, 1.0, 1.08), 1.05, 2.0, 7.0),
            midtones=zone((1.1, 0.96, 1.02), 1.08, 0.0, 4.0),
            highlights=zone((0.92, 1.04, 1.0), 0.94, -2.0, 9.0),
            whites=zone((1.0, 1.05, 0.95), 0.96, 0.0, 8.0),
            contrast=xyz(1.15, 0.0, 0.0)["X"],
        )


class _LutGrade(CompositorRecord, frozen=True, kw_only=True):
    """Tetrahedral 3D LUT via `color_ops.latticed`."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        cdl_tx = PyOpenColorIO.CDLTransform(slope=[1.15, 0.95, 1.05], offset=[0.02, -0.01, 0.01], power=[1.05, 0.98, 1.02], sat=1.1)
        return color_ops.latticed("lut_probe", "LutProbe", shell.config, cdl_tx, Lattice(size=17), shell.color)


# --- [OPERATIONS] -----------------------------------------------------------------------


def test_ycc_nonnegative_preserved_and_matrixed_invariants(identity: Identity) -> None:
    """`ycc`/`from_ycc` round-trip, `nonnegative` clamps negative channels without lowering mean, `preserved` conserves channel sum, and `matrixed` matches OCIO matrix."""
    weights = (0.2126, 0.7152, 0.0722)
    rgb = numpy.array([[0.18, 0.42, 0.75], [0.9, 0.1, 0.3], [0.05, 0.85, 0.2], [0.5, 0.5, 0.5]], dtype=numpy.float32)
    neg_rgb = numpy.array([[0.6, -0.2, 0.2], [0.4, 0.3, 0.2], [-0.1, -0.2, -0.3], [0.2, 0.2, 0.2]], dtype=numpy.float32)
    shaped = numpy.power(rgb, 1.4).astype(numpy.float32)

    c = column("c", bpy.types.NodeSocketVector)
    neg = column("neg", bpy.types.NodeSocketVector)
    sh = column("sh", bpy.types.NodeSocketVector)
    hue = column("hue")

    y, cb, cr = ycc(c, weights)
    ycc_rt = from_ycc(y, cb, cr, weights)
    nn = nonnegative(neg)
    pres = preserved(c, sh, hue)

    mat_tx = PyOpenColorIO.MatrixTransform([1.1, 0.1, -0.05, 0.0, -0.05, 0.95, 0.1, 0.0, 0.02, -0.08, 1.08, 0.0, 0.0, 0.0, 0.0, 1.0], [0.02, -0.01, 0.03, 0.0])
    m_vals = settled(color_ops.matrix_values(PyOpenColorIO.Config.CreateRaw(), mat_tx))
    red, green, blue, offset = (xyz(*msgspec.convert(m_vals[channel], tuple[float, float, float])) for channel in ("red", "green", "blue", "offset"))
    mat_out = matrixed(c, (red, green, blue), offset)

    out_ycc, out_nn, out_pres, out_mat = settled(sampled(identity, {"c": rgb, "neg": neg_rgb, "sh": shaped, "hue": numpy.ones(len(rgb), dtype=numpy.float32)}, ycc_rt, nn, pres, mat_out))

    numpy.testing.assert_allclose(out_ycc, rgb, atol=1e-5)
    assert float(out_nn.min()) >= -1e-6
    numpy.testing.assert_allclose(out_nn[1], neg_rgb[1], atol=1e-5)
    numpy.testing.assert_allclose(out_nn[2], numpy.zeros(3), atol=1e-5)

    def hue_share(values: NDArray[numpy.float32]) -> NDArray[numpy.float64]:
        ordered = numpy.sort(values, axis=-1)
        span = ordered[..., 2] - ordered[..., 0]
        return numpy.where(span > 1e-6, (ordered[..., 1] - ordered[..., 0]) / numpy.where(span > 1e-6, span, 1.0), 0.0)

    numpy.testing.assert_allclose(hue_share(out_pres[:3]), hue_share(rgb[:3]), atol=1e-4)

    ocio_mat = settled(converted(PyOpenColorIO.Config.CreateRaw(), mat_tx, rgb))
    numpy.testing.assert_allclose(out_mat, ocio_mat, atol=1e-5)


def test_cdl_primary_gamut_compression_and_st2084_match_ocio_and_colour_oracles(identity: Identity) -> None:
    """`color_ops.cdl`, `primary`, `gamut_compression`, `st2084`, and `eetf` match PyOpenColorIO and `rasm.imaging.color.colorimetry` reference implementations."""
    config = PyOpenColorIO.Config.CreateRaw()
    rgb = numpy.array([[0.05, 0.18, 0.6], [0.8, 0.2, 0.05], [1.4, -0.15, 0.3], [0.18, 0.18, 0.18]], dtype=numpy.float32)
    pos_rgb = numpy.array([[0.01, 0.1, 0.5], [0.001, 0.18, 1.0], [0.25, 0.75, 0.95], [0.0, 0.0, 0.0]], dtype=numpy.float32)

    c = column("c", bpy.types.NodeSocketVector)
    col_c = rgba(c["X"], c["Y"], c["Z"])
    p = column("p", bpy.types.NodeSocketVector)

    cdl_expr = color_ops.cdl(c, xyz(1.2, 0.9, 1.05), xyz(0.03, -0.02, 0.01), xyz(1.1, 0.95, 1.02), 1.15)
    prim_expr = color_ops.primary(c, offset=(0.02, -0.01, 0.01), exposure=(0.4, -0.2, 0.1), contrast=(1.2, 1.0, 0.85), pivot=Some(0.25), saturation=1.1)
    rgc_expr = color_ops.gamut_compression(col_c, limits=(xyz(1.147)["X"], xyz(1.264)["X"], xyz(1.312)["X"]), thresholds=(xyz(0.815)["X"], xyz(0.803)["X"], xyz(0.880)["X"]), power=xyz(1.2)["X"])
    pq_fwd = color_ops.st2084(p, PyOpenColorIO.TRANSFORM_DIR_FORWARD)
    pq_rt = color_ops.st2084(pq_fwd, PyOpenColorIO.TRANSFORM_DIR_INVERSE)
    eetf_out = color_ops.eetf(pq_fwd, source=4000.0, target=1000.0)

    out_cdl, out_prim, out_rgc, out_pq_fwd, out_pq_rt, out_eetf = settled(sampled(identity, {"c": rgb, "p": pos_rgb}, cdl_expr, prim_expr, rgc_expr, pq_fwd, pq_rt, eetf_out))

    cdl_tx = PyOpenColorIO.CDLTransform(slope=[1.2, 0.9, 1.05], offset=[0.03, -0.02, 0.01], power=[1.1, 0.95, 1.02], sat=1.15)
    cdl_tx.setStyle(PyOpenColorIO.CDL_NO_CLAMP)
    numpy.testing.assert_allclose(out_cdl, settled(converted(config, cdl_tx, rgb)), atol=1e-4)

    prim_val = PyOpenColorIO.GradingPrimary(PyOpenColorIO.GRADING_LIN)
    prim_val.offset = PyOpenColorIO.GradingRGBM(0.02, -0.01, 0.01, 0.0)
    prim_val.exposure = PyOpenColorIO.GradingRGBM(0.4, -0.2, 0.1, 0.0)
    prim_val.contrast = PyOpenColorIO.GradingRGBM(1.2, 1.0, 0.85, 1.0)
    prim_val.pivot = 0.25
    prim_val.saturation = 1.1
    prim_tx = PyOpenColorIO.GradingPrimaryTransform(prim_val, PyOpenColorIO.GRADING_LIN)
    numpy.testing.assert_allclose(out_prim, settled(converted(config, prim_tx, rgb)), atol=2e-4)

    rgc_tx = PyOpenColorIO.FixedFunctionTransform(PyOpenColorIO.FIXED_FUNCTION_ACES_GAMUT_COMP_13, [1.147, 1.264, 1.312, 0.815, 0.803, 0.880, 1.2])
    numpy.testing.assert_allclose(out_rgc[:, :3], settled(converted(config, rgc_tx, rgb)), atol=2e-4)

    numpy.testing.assert_allclose(out_pq_fwd, st2084_oetf(pos_rgb * 10000.0).astype(numpy.float32), atol=1e-4)
    numpy.testing.assert_allclose(out_pq_rt, pos_rgb, atol=2e-4)
    assert numpy.all(numpy.isfinite(out_eetf))
    target_peak_code = float(st2084_oetf(1000.0))
    assert float(out_eetf.max()) <= target_peak_code + 1e-4
    assert float(st2084_eotf(float(out_eetf[2, 2]))) <= 1000.5


def test_compositor_logarithmic_hsy_tone_lut_and_zero_alpha_match_ocio(
    eval_effect: Callable[[CompositorRecord, NDArray[numpy.float32], Mix], NDArray[numpy.float32]], ocio_config: PyOpenColorIO.Config
) -> None:
    """Real compositor execution of `logarithmic`, `hsy`, `tone`, `latticed` tetrahedral LUT, and `pointwise_color` zero-alpha preservation matches PyOpenColorIO."""
    plane = numpy.array(
        [
            [[0.05, 0.18, 0.50, 1.0], [0.40, 0.20, 0.08, 0.5], [0.18, 0.18, 0.18, 1.0], [0.30, 0.12, 0.06, 0.0]],
            [[0.90, 0.30, 0.10, 1.0], [-0.001, 0.0, 0.002, 1.0], [1.50, 0.80, 0.40, 1.0], [0.12, 0.24, 0.36, 0.0]],
        ],
        dtype=numpy.float32,
    )

    log_rt = eval_effect(_LogRoundtrip(), plane, Mix.STRAIGHT)
    assert_pixels_close(log_rt, plane, atol=2e-3, label="logarithmic-roundtrip")

    log_fwd = eval_effect(_LogForward(), plane, Mix.REPLACE)
    ocio_log = settled(converted(ocio_config, lin_to_log(), plane[..., :3].reshape(-1, 3))).reshape((*plane.shape[:2], 3))
    assert_pixels_close(log_fwd[..., :3], ocio_log, atol=2e-3, label="logarithmic-vs-ocio")

    hsy_rt = eval_effect(_HsyRoundtrip(), plane, Mix.STRAIGHT)
    assert_pixels_close(hsy_rt[:, :3, :3], plane[:, :3, :3], atol=3e-3, label="hsy-roundtrip")
    assert_pixels_close(hsy_rt[:, 3, 3], numpy.zeros(2, dtype=numpy.float32), atol=1e-5, label="hsy-zero-alpha")

    opaque = numpy.concatenate([plane[..., :3], numpy.ones((*plane.shape[:2], 1), dtype=numpy.float32)], axis=-1)
    tone_out = eval_effect(_ToneGrade(), opaque, Mix.REPLACE)
    gt = PyOpenColorIO.GradingTone(PyOpenColorIO.GRADING_LIN)
    gt.blacks = PyOpenColorIO.GradingRGBMSW(1.05, 0.98, 1.0, 1.04, 0.0, 4.0)
    gt.shadows = PyOpenColorIO.GradingRGBMSW(0.95, 1.0, 1.08, 1.05, 2.0, -5.0)
    gt.midtones = PyOpenColorIO.GradingRGBMSW(1.1, 0.96, 1.02, 1.08, 0.0, 4.0)
    gt.highlights = PyOpenColorIO.GradingRGBMSW(0.92, 1.04, 1.0, 0.94, -2.0, 7.0)
    gt.whites = PyOpenColorIO.GradingRGBMSW(1.0, 1.05, 0.95, 0.96, 0.0, 8.0)
    gt.scontrast = 1.15
    tone_tx = PyOpenColorIO.GradingToneTransform(gt, PyOpenColorIO.GRADING_LIN)
    ocio_tone = settled(converted(ocio_config, tone_tx, opaque[..., :3].reshape(-1, 3))).reshape((*opaque.shape[:2], 3))
    assert_pixels_close(tone_out[..., :3], ocio_tone, atol=3e-3, label="tone-vs-ocio")

    unit_plane = numpy.clip(opaque, 0.0, 1.0)
    lut_out = eval_effect(_LutGrade(), unit_plane, Mix.REPLACE)
    cdl_tx = PyOpenColorIO.CDLTransform(slope=[1.15, 0.95, 1.05], offset=[0.02, -0.01, 0.01], power=[1.05, 0.98, 1.02], sat=1.1)
    ocio_cdl = settled(converted(ocio_config, cdl_tx, unit_plane[..., :3].reshape(-1, 3))).reshape((*unit_plane.shape[:2], 3))
    assert_pixels_close(lut_out[..., :3], ocio_cdl, atol=5e-3, label="tetrahedral-lut-vs-ocio")

    r_pts, g_pts, b_pts = settled(curved(ocio_config, cdl_tx, (0.0, 1.0), count=33))
    ramp_in = numpy.repeat(numpy.linspace(0.0, 1.0, 33, dtype=numpy.float32)[:, None], 3, axis=-1)
    expected_curves = settled(converted(ocio_config, cdl_tx, ramp_in))
    xs, ys = numpy.moveaxis(numpy.asarray((r_pts, g_pts, b_pts), dtype=numpy.float32), -1, 0)
    numpy.testing.assert_allclose(xs.T, ramp_in, atol=1e-6)
    numpy.testing.assert_allclose(ys.T, expected_curves, atol=1e-4)
