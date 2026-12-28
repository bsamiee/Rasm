"""Captures and resamples an ordered compositor effect stack."""

from dataclasses import dataclass, field
from functools import partial
from typing import Self

import bpy
from expression import Ok, Option, option
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.lifecycle.identity import Identity
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.ids.references import IdReference
from rasm.rasters.color.viewing import DisplayView
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.hashes import ContentHash
from rasm.render_sessions.previews.fingerprints import content_fingerprint
from rasm.render_sessions.previews.runtime import PreviewScene

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(frozen=True, slots=True, kw_only=True)
class Sampling:
    """Ordered compositor inputs at a captured scene position and OCIO context."""

    scene: IdReference[bpy.types.Scene]
    entries: tuple[tuple[str, Option[ContentHash]], ...]
    view: Option[DisplayView]
    frame: SceneFrame
    timing: tuple[int, float, int, int]
    config_key: str
    config: PyOpenColorIO.Config = field(compare=False, repr=False)

    @classmethod
    def of(cls, config: PyOpenColorIO.Config, scene: bpy.types.Scene, entries: tuple[bpy.types.SceneCompositorEffect, ...], view: Option[DisplayView]) -> Outcome[Self]:
        """Returns the sampling of the entries at the scene's current frame, faulting where an entry's content fails to capture."""
        return content_fingerprint(entries).map(
            lambda content: cls(
                scene=IdReference.of(scene),
                entries=tuple(zip((entry.name for entry in entries), content, strict=True)),
                view=view,
                frame=SceneFrame.of(scene),
                timing=cls.clock(scene),
                config_key=config.getCacheID(config.getCurrentContext()),
                config=config,
            )
        )

    @property
    def cached(self) -> bool:
        """Whether every entry's content hashed, so an equal later sampling reuses the published result."""
        return all(key.is_some() for _, key in self.entries)

    @staticmethod
    def clock(scene: bpy.types.Scene) -> tuple[int, float, int, int]:
        """Returns the native frame rate and time remapping parameters."""
        render = scene.render
        return render.fps, render.fps_base, render.frame_map_old, render.frame_map_new

    def sampled(self, identity: Identity, pixels: NDArray[numpy.float32], *, preview: PreviewScene | None = None) -> Outcome[NDArray[numpy.float32]]:
        """Renders the pixels through the entries and closes them through the view."""
        runner, config = preview or PreviewScene(), PyOpenColorIO.GetCurrentConfig()

        def resolved(scene: bpy.types.Scene) -> Outcome[NDArray[numpy.float32]]:
            entries = accumulated(
                option.of_optional(scene.compositor_effects.get(name)).to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member=name)) for name, _ in self.entries
            )

            def current(chosen: tuple[bpy.types.SceneCompositorEffect, ...]) -> Outcome[NDArray[numpy.float32]]:
                return (
                    content_fingerprint(chosen)
                    .filter_with(lambda keys: keys == tuple(key for _, key in self.entries), lambda _: Fault.of(Reason.UNMET, scene, member="captured compositor entries"))
                    .bind(lambda _: runner.sampled(identity, scene, chosen, pixels, time=self.frame))
                )

            return entries.filter_with(
                lambda _: self.timing == self.clock(scene) and self.config_key == config.getCacheID(config.getCurrentContext()),
                lambda _: Fault.of(Reason.UNMET, scene, member="captured scene timing and color configuration"),
            ).bind(current)

        return self.scene.resolve().bind(resolved).bind(lambda values: self.view.map(lambda view: view.form(self.config, values)).default_value(Ok(values)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Sampling"]
