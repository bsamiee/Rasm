"""Compositor coordinates (`FrameSpace.placed` SVD/singular, `pinned` homography, `folded`/`extended` borders), filters (`ranked` Batcher sort, `bilateral`, `block_mean`), and all 10 `shapes` SDF primitives & `Join` booleans."""

from collections.abc import Callable
from math import pi
from typing import override

import bpy
from expression import Ok, Some
import numpy as np
import numpy.typing as npt
import pytest
from rasm_blender_testing.pixels import assert_pixels_close

from rasm_extension.data import Identity
from rasm_extension.nodes import column, Expr, rgba, sampled, vector, xyz
from rasm_extension.render import (
    angular,
    bilateral,
    block_mean,
    Border,
    box,
    CompositorRecord,
    coverage,
    cross,
    diamond,
    ellipse,
    extended,
    filters,
    folded,
    GraphInputs,
    grid,
    heart,
    Join,
    lattice,
    line,
    linear,
    Mix,
    pin_rows,
    pinned,
    polygon,
    radial,
    rectangular,
    stroke,
    triangle,
)
from rasm_imaging import Homography, Quad
from rasm_records import Outcome
from rasm_testing import settled

# --- [MODELS] ---------------------------------------------------------------------------


class _PlacedRecord(CompositorRecord, frozen=True):
    """Places source via `FrameSpace.placed` with configurable scale and rotation."""

    scale: tuple[float, float] = (1.0, 1.0)
    rotation: float = 0.0

    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        space = shell.space
        fwd = space.placement((0.0, 0.0, 0.0), self.rotation, (*self.scale, 1.0), (0.0, 0.0, 0.0), (0.5, 0.5, 0.0))
        return Ok(space.placed(shell.color, fwd))


class _ExtendedRecord(CompositorRecord, frozen=True):
    """Samples shifted UV coordinates across one `Border` mode."""

    border: Border = Border.BLACK
    shift: float = 0.5

    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        space = shell.space
        uv = space.sampled(vector("ADD", space.fraction, (self.shift, 0.0, 0.0)))
        return Ok(extended(shell.color, uv, self.border, clipped=False, interpolation="Nearest"))


class _RankedRecord(CompositorRecord, frozen=True):
    """Evaluates Batcher merge sort `filters.ranked` over a 5-tap cross at one rank."""

    rank: int = 1

    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        offsets = ((0.0, 0.0), (-1.0, 0.0), (1.0, 0.0), (0.0, -1.0), (0.0, 1.0))
        val, count = filters.ranked(shell.color["Red"], offsets, self.rank)
        return Ok(rgba(val, count, 0.0, 1.0))


class _BilateralRecord(CompositorRecord, frozen=True):
    """Evaluates bilateral grid on a constant value plane."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        out = bilateral(shell.color["Red"], shell.color["Green"], shell.color["Alpha"], shell.space, 0.0, bounds=(0.0, 1.0), pairs=2, radius=0.1)
        return Ok(rgba(out, out, out, 1.0))


class _BlockMeanRecord(CompositorRecord, frozen=True):
    """Evaluates `block_mean` at `length=0.5`."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        return Ok(block_mean(shell.space, shell.color, 0.5))


# --- [OPERATIONS] -----------------------------------------------------------------------


def test_all_10_sdf_primitives_join_coverage_gradients_and_folded_match_analytic_oracles(identity: Identity) -> None:
    """All 10 `shapes` SDF primitives, smooth `Join` booleans, `coverage`, gradients, and `folded` borders match closed-form analytic values."""
    pts = np.array([[0.0, 0.0, 0.0], [0.5, 0.0, 0.0], [0.0, 0.5, 0.0], [0.25, 0.25, 0.0], [1.5, 0.0, 0.0]], dtype=np.float32)
    coords = np.array([-0.25, 0.3, 1.25, 2.75], dtype=np.float32)
    p = column("p", bpy.types.NodeSocketVector)
    u = column("u")

    b_sdf = box(p, xyz(0.8)["X"], xyz(0.4)["X"], xyz(0.0)["X"])
    s_sdf = stroke(p, xyz(-0.2, 0.0), xyz(0.2, 0.0), 0.1, 0.1)
    e_sdf = ellipse(p, xyz(1.0)["X"], xyz(1.0)["X"], xyz(2.0)["X"])
    c_sdf = cross(p, xyz(1.0)["X"], xyz(0.2)["X"], xyz(1.0)["X"], xyz(0.0)["X"])
    t_sdf = triangle(p, xyz(-0.5, -0.5), xyz(0.5, -0.5), xyz(0.0, 0.5), xyz(0.0)["X"])
    poly_sdf = polygon(p, xyz(0.5)["X"], 4.0, xyz(0.0)["X"], xyz(0.0)["X"])
    h_sdf = heart(p, xyz(1.0)["X"])
    l_sdf = line(p, xyz(1.0)["X"], xyz(0.2)["X"], xyz(0.0)["X"], xyz(1.0)["X"])
    lat_d, _ = lattice(p, xyz(0.5)["X"], xyz(0.5)["X"], xyz(0.0)["X"], xyz(0.1)["X"])
    g_sdf = grid(p, xyz(0.5)["X"], xyz(0.5)["X"], xyz(0.1)["X"], xyz(0.0)["X"])

    joined_u = b_sdf.joined(e_sdf, xyz(0.1)["X"], Join.UNION)
    joined_i = b_sdf.joined(e_sdf, xyz(0.1)["X"], Join.INTERSECTION)
    joined_d = b_sdf.joined(e_sdf, xyz(0.1)["X"], Join.DIFFERENCE)
    cov = coverage(b_sdf.distance, Some(b_sdf.width), 0.0, 0.02)

    grad_lin = linear(p, xyz(1.0)["X"], xyz(0.0)["X"])
    grad_rad = radial(p, xyz(1.0)["X"], xyz(1.0)["X"])
    grad_ang = angular(p)
    grad_dia = diamond(p, xyz(1.0)["X"])
    grad_rec = rectangular(p, xyz(0.5)["X"], xyz(0.5)["X"])

    results = settled(
        sampled(
            identity,
            {"p": pts},
            b_sdf.distance,
            s_sdf.distance,
            e_sdf.distance,
            c_sdf.distance,
            t_sdf.distance,
            poly_sdf.distance,
            h_sdf.distance,
            l_sdf.distance,
            lat_d,
            g_sdf.distance,
            joined_u.distance,
            joined_i.distance,
            joined_d.distance,
            cov,
            grad_lin,
            grad_rad,
            grad_ang,
            grad_dia,
            grad_rec,
        )
    )
    d_box, d_str, d_ell, d_cross, d_tri, d_poly, d_heart, d_line, d_lat, d_grid, d_u, d_i, d_d, d_cov, g_lin, g_rad, g_ang, g_dia, g_rec = results

    assert d_box[0] == pytest.approx(-0.2, abs=1e-4)
    assert d_box[1] == pytest.approx(0.1, abs=1e-4)
    assert d_str[0] == pytest.approx(-0.1, abs=1e-4)
    assert d_str[1] == pytest.approx(0.2, abs=1e-4)
    assert d_ell[0] == pytest.approx(-0.5, abs=1e-4)
    assert d_ell[1] == pytest.approx(0.0, abs=1e-4)
    assert d_cross[0] == pytest.approx(-0.1, abs=1e-4)
    assert d_cross[4] == pytest.approx(1.0, abs=1e-4)
    assert d_tri[0] == pytest.approx(-0.2236068, abs=1e-4)
    assert d_tri[4] == pytest.approx(1.118034, abs=1e-4)
    assert d_poly[0] == pytest.approx(-0.3535534, abs=1e-4)
    assert d_poly[1] == pytest.approx(0.0, abs=1e-4)
    assert d_poly[4] == pytest.approx(1.0, abs=1e-4)
    assert d_heart[0] < -0.3
    assert d_heart[4] > 0.9
    assert d_line[0] == pytest.approx(-0.1, abs=1e-4)
    np.testing.assert_allclose(d_lat, d_grid, atol=1e-5)
    assert np.all(d_u <= np.minimum(d_box, d_ell) + 1e-5)
    assert np.all(d_i >= np.maximum(d_box, d_ell) - 1e-5)
    assert np.all(d_d >= np.maximum(d_box, -d_ell) - 1e-5)
    assert d_cov[0] == pytest.approx(1.0, abs=1e-5)
    assert d_cov[4] == pytest.approx(0.0, abs=1e-5)
    assert g_lin[1] == pytest.approx(0.5, abs=1e-5)
    assert g_rad[1] == pytest.approx(0.5, abs=1e-5)
    assert g_ang[2] == pytest.approx(0.25, abs=1e-5)
    assert g_dia[3] == pytest.approx(0.5, abs=1e-5)
    assert g_rec[1] == pytest.approx(1.0, abs=1e-5)

    f_blk, c_blk = folded(Border.BLACK, u)
    f_clm, _ = folded(Border.CLAMP, u)
    f_per, _ = folded(Border.PERIODIC, u)
    f_mir, _ = folded(Border.MIRROR, u)
    out_blk, out_cblk, out_clm, out_per, out_mir = settled(sampled(identity, {"u": coords}, f_blk, c_blk, f_clm, f_per, f_mir))
    np.testing.assert_allclose(out_blk, [0.0, 0.3, 1.0, 1.0], atol=1e-5)
    np.testing.assert_allclose(out_cblk, [0.0, 1.0, 0.0, 0.0], atol=1e-5)
    np.testing.assert_allclose(out_clm, [0.0, 0.3, 1.0, 1.0], atol=1e-5)
    np.testing.assert_allclose(out_per, [0.75, 0.3, 0.25, 0.75], atol=1e-5)
    np.testing.assert_allclose(out_mir, [0.25, 0.3, 0.75, 0.75], atol=1e-5)


def test_pinned_homography_matches_rasm_imaging_homography(identity: Identity) -> None:
    """`pinned(..., forward=True)` matches `rasm_imaging.Homography.to_image` on convex quad projections."""
    quad = Quad(corners=((0.1, 0.15), (0.85, 0.2), (0.9, 0.9), (0.15, 0.8)))
    hom_opt = settled(Homography.of(quad))
    assert hom_opt.is_some()
    rows = pin_rows(hom_opt)
    uvs = np.array([[0.2, 0.3, 1.0], [0.7, 0.4, 1.0], [0.5, 0.8, 1.0]], dtype=np.float32)

    frac = column("f", bpy.types.NodeSocketVector)
    mapped = pinned(frac, (xyz(*rows["first"]), xyz(*rows["second"]), xyz(*rows["third"])), forward=True)
    (out,) = settled(sampled(identity, {"f": uvs}, mapped))

    ref = hom_opt.value.to_image(uvs[:, :2].astype(np.float64))
    np.testing.assert_allclose(out[:, :2], ref, atol=1e-4)
    np.testing.assert_allclose(out[:, 2], np.ones(len(uvs), dtype=np.float32), atol=1e-5)


def test_framespace_placed_svd_reflection_and_singular_transparency(eval_effect: Callable[[CompositorRecord, npt.NDArray[np.float32], Mix], npt.NDArray[np.float32]]) -> None:
    """`FrameSpace.placed` preserves pixels under 180-degree rotation and negative-determinant reflection, and outputs transparent black on singular scale."""
    plane = np.zeros((4, 4, 4), dtype=np.float32)
    plane[0, 0] = (1.0, 0.2, 0.1, 1.0)
    plane[0, 3] = (0.1, 1.0, 0.2, 1.0)
    plane[3, 0] = (0.2, 0.1, 1.0, 1.0)
    plane[3, 3] = (0.8, 0.8, 0.1, 1.0)

    singular = eval_effect(_PlacedRecord(scale=(0.0, 1.0)), plane, Mix.REPLACE)
    assert_pixels_close(singular, np.zeros_like(plane), atol=1e-5, label="svd-singular-transparent")

    reflected = eval_effect(_PlacedRecord(scale=(-1.0, 1.0)), plane, Mix.REPLACE)
    assert_pixels_close(reflected, plane[:, ::-1, :], atol=2e-2, label="svd-reflection-x")

    rotated_pi = eval_effect(_PlacedRecord(rotation=pi), plane, Mix.REPLACE)
    assert_pixels_close(rotated_pi, plane[::-1, ::-1, :], atol=2e-2, label="svd-rotate-pi")


@pytest.mark.parametrize(
    "border, expected_col", [(Border.BLACK, (0.0, 0.0, 0.0, 0.0)), (Border.CLAMP, (0.8, 0.0, 0.0, 1.0)), (Border.PERIODIC, (0.2, 0.0, 0.0, 1.0)), (Border.MIRROR, (0.8, 0.0, 0.0, 1.0))]
)
def test_extended_handles_all_four_border_modes(
    eval_effect: Callable[[CompositorRecord, npt.NDArray[np.float32], Mix], npt.NDArray[np.float32]], border: Border, expected_col: tuple[float, float, float, float]
) -> None:
    """`extended` produces exact black, clamp, periodic, and mirror samples past the right image edge."""
    ramp = np.array([[[0.2, 0.0, 0.0, 1.0], [0.4, 0.0, 0.0, 1.0], [0.6, 0.0, 0.0, 1.0], [0.8, 0.0, 0.0, 1.0]]] * 4, dtype=np.float32)
    out = eval_effect(_ExtendedRecord(border=border, shift=0.5), ramp, Mix.REPLACE)
    assert_pixels_close(out[2, 2], np.array(expected_col, dtype=np.float32), atol=2e-2, label=f"border-{border.name}")


@pytest.mark.parametrize("rank", [1, 3, 5])
def test_ranked_batcher_sort_matches_numpy_order_statistics(
    eval_effect: Callable[[CompositorRecord, npt.NDArray[np.float32], Mix], npt.NDArray[np.float32]], rank: int
) -> None:
    """`filters.ranked` returns exact k-th order statistics and interior/corner in-bounds tap counts."""
    vals = np.random.default_rng(19).uniform(0.1, 0.9, size=(4, 4)).astype(np.float32)
    plane = np.stack([vals, vals, vals, np.ones_like(vals)], axis=-1)
    out = eval_effect(_RankedRecord(rank=rank), plane, Mix.REPLACE)
    center_taps = sorted((vals[1, 1], vals[1, 0], vals[1, 2], vals[0, 1], vals[2, 1]), reverse=True)
    assert float(out[1, 1, 0]) == pytest.approx(center_taps[rank - 1], abs=1e-4)
    assert float(out[1, 1, 1]) == pytest.approx(5.0, abs=1e-4)
    assert float(out[0, 0, 1]) == pytest.approx(3.0, abs=1e-4)


def test_bilateral_preserves_constants_and_edges_and_block_mean_averages_quadrants(
    eval_effect: Callable[[CompositorRecord, npt.NDArray[np.float32], Mix], npt.NDArray[np.float32]],
) -> None:
    """`bilateral` preserves constant fields and sharp guide edges while smoothing same-side perturbations, and `block_mean` averages 2x2 quadrants."""
    const = np.full((4, 4, 4), (0.35, 0.35, 0.35, 1.0), dtype=np.float32)
    assert_pixels_close(eval_effect(_BilateralRecord(), const, Mix.REPLACE)[..., 0], np.full((4, 4), 0.35, dtype=np.float32), atol=1e-3, label="bilateral-constant")

    step = np.full((8, 8, 4), (0.2, 0.2, 0.0, 1.0), dtype=np.float32)
    step[:, 4:, :2] = 0.8
    step[4, 2, 0] = 0.26
    bi_edge = eval_effect(_BilateralRecord(), step, Mix.REPLACE)[..., 0]
    assert float(bi_edge[4, 2]) < 0.255
    assert float(bi_edge[4, 5] - bi_edge[4, 2]) > 0.45

    quad_img = np.zeros((4, 4, 4), dtype=np.float32)
    quad_img[:2, :2] = (0.2, 0.4, 0.6, 1.0)
    quad_img[0, 0, 0] = 0.6
    quad_img[2:, 2:] = (0.8, 0.2, 0.4, 1.0)
    quad_img[..., 3] = 1.0
    bm_out = eval_effect(_BlockMeanRecord(), quad_img, Mix.REPLACE)
    assert_pixels_close(bm_out[:2, :2, 0], np.full((2, 2), 0.3, dtype=np.float32), atol=2e-3, label="block-mean-tl")
    assert_pixels_close(bm_out[2:, 2:, 0], np.full((2, 2), 0.8, dtype=np.float32), atol=2e-3, label="block-mean-br")
