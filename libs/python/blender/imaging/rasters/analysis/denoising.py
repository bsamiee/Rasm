"""Offline spatial denoising of render-linear image planes."""

from functools import partial

from expression import Error, Ok
import mitsuba_oidn
import numpy
from numpy.typing import NDArray

from rasm.rasters.files.buffers import applied
from rasm.records.faults import Fault, Outcome, Reason

# --- [OPERATIONS] -----------------------------------------------------------------------


def denoise(
    color: NDArray[numpy.float32],
    guides: tuple[()] | tuple[NDArray[numpy.float32]] | tuple[NDArray[numpy.float32], NDArray[numpy.float32]] = (),
    /,
    *,
    device: mitsuba_oidn.Device | None = None,
    quality: mitsuba_oidn.Quality = mitsuba_oidn.Quality.High,
    clean_aux: bool = False,
    straight: bool = False,
) -> Outcome[NDArray[numpy.float32]]:
    """Filters render-linear RGB(A) with optional aligned albedo and normal, in that order.

    RGBA is associated by default and retains its original alpha. Reuse a native device
    across frames or AOVs in one job. Enable `clean_aux` for noise-free guides.

    Returns:
        Filtered pixels in the source layout or a native processing fault.
    """
    try:
        owner = mitsuba_oidn.Device() if device is None else device
        native = owner.new_filter()
        native.hdr, native.quality, native.clean_aux = True, quality, clean_aux
        return Ok(applied(partial(_filtered, owner, native, guides), color, straight=straight))
    except (RuntimeError, TypeError, ValueError) as error:
        return Error(Fault.of(Reason.FAILED, denoise, error.with_traceback(None)))


def _filtered(device: mitsuba_oidn.Device, native: mitsuba_oidn.Filter, guides: tuple[NDArray[numpy.float32], ...], color: NDArray[numpy.float32], /) -> NDArray[numpy.float32]:
    bind = partial(_bound, device, native)
    planes = (color, *(numpy.ascontiguousarray(guide[..., :3]) for guide in guides))
    for name, plane in zip(("color", "albedo", "normal"), planes, strict=False):
        if (staged := bind(name, plane)) is not None:
            staged.write(numpy.ascontiguousarray(plane))

    output = numpy.empty_like(color, order="C")
    staged = bind("output", output)
    native.execute()
    if staged is not None:
        staged.read(output)
    return output


def _bound(device: mitsuba_oidn.Device, native: mitsuba_oidn.Filter, name: str, plane: NDArray[numpy.float32], /) -> mitsuba_oidn.Buffer | None:
    if device.can_share(plane):
        native.set_image(name, plane)
        return None
    height, width = plane.shape[:2]
    staged = device.new_buffer(plane.nbytes, mitsuba_oidn.Storage.Device)
    native.set_image(name, staged, mitsuba_oidn.Format.Float3, width, height)
    return staged


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["denoise"]
