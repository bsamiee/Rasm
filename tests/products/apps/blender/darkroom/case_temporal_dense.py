"""An analytic subpixel motion and alpha reference for the packaged temporal effect."""

from importlib import import_module
from pathlib import Path
from types import ModuleType

import bpy
from expression import Ok
import numpy as np
import numpy.typing as npt

# --- [OPERATIONS] -----------------------------------------------------------------------


def _matched(artifacts: Path, name: str, actual: npt.ArrayLike, expected: npt.ArrayLike, tolerance: float, *, origin: tuple[int, ...] = ()) -> None:
    reference = np.asarray(expected, dtype=np.float32)
    measured = np.asarray(actual, dtype=np.float32)
    try:
        np.testing.assert_allclose(measured, reference, rtol=0, atol=tolerance, err_msg=name)
    except AssertionError as error:
        difference = measured - reference if measured.shape == reference.shape else np.empty(0, dtype=np.float32)
        coordinate = np.unravel_index(np.argmax(np.nan_to_num(np.abs(difference), nan=np.inf)), difference.shape) if difference.size else ()
        worst = np.asarray((*origin, *coordinate), dtype=np.int64)
        report = artifacts / f"pixel-failure-{name}.npz"
        np.savez_compressed(report, actual=measured, expected=reference, actual_minus_expected=difference, worst_coordinate=worst)
        error.add_note(f"Pixel evidence at {report}")
        raise


# --- [COMPOSITION] ----------------------------------------------------------------------


def run(addon: ModuleType, artifacts: Path) -> None:
    """Apply asymmetric XYZW motion to two scene-linear gradients."""
    rows = import_module(f"{addon.__name__}.render.renders")
    data = import_module(f"{addon.__name__}.rasm_extension.data")
    identity = data.Identity.read(addon.__name__)
    assert isinstance(identity, Ok), identity
    scene = bpy.context.scene
    assert scene is not None
    bound = rows.temporal_denoise.settings.bound(identity.ok)
    assert isinstance(bound, Ok), bound
    settings = bound.ok.struct(scene)
    settings.value = 1.0
    settings.max_weight = 0.25
    settings.tolerance = 0.125

    row, column = np.mgrid[:9, :12].astype(np.float32)
    current_alpha = np.full(row.shape, 0.625, dtype=np.float32)
    previous_alpha = np.full(row.shape, 0.5, dtype=np.float32)
    next_alpha = np.full(row.shape, 0.75, dtype=np.float32)
    current = np.stack((current_alpha * 0.5, current_alpha * 0.5, current_alpha * 0.5, current_alpha), axis=-1)
    previous_value = previous_alpha * (0.16 + 0.02 * column + 0.025 * row)
    previous = np.stack((previous_value, previous_value, previous_value, previous_alpha), axis=-1)
    next_value = next_alpha * (0.35 + 0.03 * column + 0.015 * row)
    following = np.stack((next_value, next_value, next_value, next_alpha), axis=-1)
    motion = np.broadcast_to(np.array((-1.25, 1.5, -2.25, -0.5), dtype=np.float32), current.shape)
    reverse_previous = np.broadcast_to(np.array((4.0, -3.0, -1.25, 1.5), dtype=np.float32), current.shape)
    reverse_following = np.broadcast_to(np.array((-2.25, -0.5, 5.0, 2.0), dtype=np.float32), current.shape)
    actual = rows.temporal_denoise.blended_frame(identity.ok, scene, (current, motion), (previous, reverse_previous), (following, reverse_following))
    assert isinstance(actual, Ok), actual
    _matched(artifacts, "alpha", actual.ok[..., 3], current_alpha, 0)
    _matched(artifacts, "subpixel", actual.ok[4, 5], (0.3037666015625, 0.3037666015625, 0.3037666015625, 0.625), 1e-6, origin=(4, 5))
    _matched(artifacts, "edge", actual.ok[0, 0], (0.3125, 0.3125, 0.3125, 0.625), 1e-6, origin=(0, 0))

    opposite = rows.temporal_denoise.blended_frame(identity.ok, scene, (current, motion), (previous, reverse_following), None)
    assert isinstance(opposite, Ok), opposite
    _matched(artifacts, "disocclusion", opposite.ok, current, 0)
