"""Pixel grids a scene renders on and its camera frames, in one plane."""

from contextlib import ExitStack

import bpy
from expression import Ok, option
import msgspec

from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.rasters.frames import Raster
from rasm.records.faults import combined, Outcome
from rasm.records.transactions import unwrap
from rasm.render.resolution.overscan import base_framing
from rasm.render.resolution.regions import Framing

# --- [OPERATIONS] -----------------------------------------------------------------------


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

__all__ = ["render_rasters", "state_rasters", "stated_rasters"]
