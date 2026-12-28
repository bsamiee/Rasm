"""Overscan: a frame that reaches past its edges, with the cameras widened to keep their view, and the pixel grids such a scene renders on."""

from collections.abc import Iterable
from contextlib import ExitStack

import bpy
from expression import Ok, Option, option
import msgspec

from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.recovery import RevertibleEdit
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.rasters.frames import Raster
from rasm.records.faults import combined, Outcome
from rasm.records.transactions import unwrap
from rasm.render.cameras.framing import widened
from rasm.render.cameras.views import render_cameras
from rasm.render.resolution.regions import Framing, Whole

# --- [OPERATIONS] -----------------------------------------------------------------------


def _edit(namespace: str, /) -> RevertibleEdit[Framing]:
    return RevertibleEdit.of(namespace, "framing_recovery", Framing)


def add_overscan(scene: bpy.types.Scene, share: float, namespace: str, /, *, scope: ExitStack | None = None) -> Outcome[Framing]:
    """Grows the frame of a scene past every edge, so an effect that moves or blurs the picture finds something to draw there.

    Every camera the scene renders through widens to keep its view, and the camera frame stays the same pixels in the middle. The scene keeps what it was in the file, so `remove_overscan`
    takes it back in a later session too. A scene that is grown already, or renders a border alone, stays as it is.

    Args:
        scene: Scene to grow.
        share: Part of each side added past its two edges, 0.1 for a tenth.
        namespace: Owner of the stored state, an add-on's `manifest.id` or a script's own.
        scope: Scope that takes the change back when it closes.

    Returns:
        The framing the scene renders now, or the fault of a size Blender refuses or a scene without a camera.
    """

    def grown(before: Option[Framing]) -> Outcome[Framing]:
        current = Framing.of(scene.render, share)
        base = current if before.is_none() else msgspec.structs.replace(current, extent=Whole())

        def widen(cameras: Iterable[bpy.types.Camera]) -> Iterable[tuple[bpy.types.Camera, Snapshot]]:
            return ((camera, lens) for camera in cameras for factor in base.growth(camera).to_list() for lens in widened(camera, float(factor)).to_list())

        def written(frame: Framing) -> Outcome[Framing]:
            if not any(base.padding):
                return Ok(frame)
            size = (scene.render, frame.snapshot(scene.render.ppm_base))
            return render_cameras(scene).bind(lambda cameras: _edit(namespace).apply(scene, (size, *widen(cameras)), detail=base, scope=scope)).map(lambda _: frame)

        return base.rendered().bind(written)

    return _edit(namespace).detail(scene).bind(grown)


def remove_overscan(scene: bpy.types.Scene, namespace: str, /, *, scope: ExitStack | None = None) -> Outcome[bool]:
    """Gives a scene and its cameras the frame they had before overscan, apart from what someone changed since, answering whether it was grown."""
    return _edit(namespace).revert(scene, scope=scope).map(lambda report: report is not None)


def base_framing(scene: bpy.types.Scene, namespace: str, /) -> Outcome[Framing | None]:
    """Returns the framing a scene had before overscan grew it, `None` where nothing did."""
    return _edit(namespace).detail(scene).map(lambda held: held.to_optional())


def _stated(namespace: str, /) -> RecordProperty[tuple[Raster, Raster]]:
    return RecordProperty.of(namespace, "stated_rasters", msgspec.msgpack.Decoder(tuple[Raster, Raster]))


def state_rasters(scope: ExitStack, scene: bpy.types.Scene, namespace: str, rasters: tuple[Raster, Raster], /) -> Outcome[None]:
    """States a scene's data and camera grids until the scope unwinds, for one that shows a part of another scene's frame."""
    held = _stated(namespace)
    return held.write(scene, rasters).map(lambda _: scope.callback(lambda: unwrap(held.remove(scene)))).map(lambda _: None)


def stated_rasters(scene: bpy.types.Scene, namespace: str, /) -> Outcome[tuple[Raster, Raster] | None]:
    """Returns the data and camera grids a scene states, `None` for one that renders its own frame."""
    return _stated(namespace).read(scene).map(lambda held: held.to_optional())


def render_rasters(scene: bpy.types.Scene, namespace: str, /) -> Outcome[tuple[Raster, Raster]]:
    """Returns the data and camera grids a scene states, else those of the pixels it renders, overscan around the camera frame included."""

    def framed() -> Outcome[tuple[Raster, Raster]]:
        current = Framing.of(scene.render)
        return combined(current.rendered(), base_framing(scene, namespace)).map(lambda _, base: current.rasters(base or current))

    return stated_rasters(scene, namespace).bind(lambda stated: option.of_optional(stated).map(Ok).default_with(framed))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["add_overscan", "base_framing", "remove_overscan", "render_rasters", "stated_rasters"]
