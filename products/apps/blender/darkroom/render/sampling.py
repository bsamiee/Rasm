"""Darkroom preview sampling: pixels rendered through one scene's compositor entries at its frame and closed through a display view, keyed by each entry's content."""

from typing import Self

import bpy
from expression import Ok, Option
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.blender.data import Handle, Identity
from rasm.blender.render import fingerprinted, PreviewScene, rate
from rasm.imaging.color.processors import DisplayView
from rasm.records import ContentHash, Outcome

# --- [MODELS] ---------------------------------------------------------------------------


class Sampling(msgspec.Struct, frozen=True, kw_only=True):
    """Entries of one scene at its frame and rate in stack order, each name paired with its content hash, closed through a view under one OCIO configuration."""

    scene: Handle[bpy.types.Scene]
    entries: tuple[tuple[str, Option[ContentHash]], ...]
    view: Option[DisplayView]
    frame: tuple[float, float]
    config: str

    @classmethod
    def of(cls, config: PyOpenColorIO.Config, scene: bpy.types.Scene, entries: tuple[bpy.types.SceneCompositorEffect, ...], view: Option[DisplayView]) -> Outcome[Self]:
        """Returns the sampling of the entries at the scene's current frame, faulting where an entry's content fails to capture."""
        return fingerprinted(entries).map(
            lambda content: cls(
                scene=Handle.of(scene),
                entries=tuple(zip((entry.name for entry in entries), content, strict=True)),
                view=view,
                frame=(scene.frame_current_final, rate(scene)),
                config=config.getCacheID(),
            )
        )

    @property
    def cached(self) -> bool:
        """Whether every entry's content hashed, so an equal later sampling reuses the published result."""
        return all(key.is_some() for _, key in self.entries)

    def sampled(self, identity: Identity, pixels: NDArray[numpy.float32]) -> Outcome[NDArray[numpy.float32]]:
        """Renders the pixels through the entries and closes them through the view."""
        return (
            PreviewScene()
            .sampled_from(identity, self.scene, tuple(name for name, _ in self.entries), pixels)
            .bind(lambda values: self.view.map(lambda view: view.form(PyOpenColorIO.GetCurrentConfig(), values)).default_value(Ok(values)))
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Sampling"]
